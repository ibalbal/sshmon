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
session id: 01a2ad98-4e5e-7b20-b3c2-343f4aac04a2
--------
user
You are conducting **Round 4 (final re-verification) read-only adversarial code review** of **TERM-size-B** in the current working directory (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7`).

Do NOT modify any files. Read-only inspection only.

## Context & Governing Specs
- Authoritative contract: `docs/refactor/cards/TERM-size-contract.md`
- Approved B spec (Codex R6 APPROVE): `/tmp/airtty-term-size-bc-final-specs.md` §二
- Coding rules: `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, and repo standards gate `scripts/check-apple-standards.sh:199-215`
- Prior reviews:
  - Round 1: `docs/refactor/dispatch/TERM-size-B-review-codex.last.md` (`P0: 0 | P1: 7 | P2: 7`)
  - Round 2: `docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md` (`P0: 0 | P1: 4 | P2: 5`)
  - Round 3: `docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md` (`P0: 0 | P1: 2 | P2: 3`)

## Protected TERM-size-A Boundary (MUST BE 0 DIFF)
Verify via `git diff HEAD --exit-code` and untracked inventory that NONE of these TERM-size-A files were modified or added:
- `mesh/proto/`
- `mesh/ptyhost/`
- `mesh/connsvc/`
- `mesh/conn/wire_pty.go`
- `mesh/conn/testdata/contract/p2-09/hello*.json`
- `mesh/conn/testdata/contract/p2-11/hello*.json`

## Summary of Round 3 Structural Fixes Applied
### Round 3 P1s (Both structurally redesigned in `TerminalSessionTransportWriter.swift`)
1. **R3 P1 #1 (Same-handle reconnect submitting shared observer's offline resize)**:
   - Replaced the single target struct with `LiveConnectionTarget` (requiring `parsed.online && delivered.online && parsed.connectionEpoch == delivered.connectionEpoch` in addition to matching `attachEpoch`, `handleID`, `sessionID`, `permissionEpoch`) for explicit live local resize intents (`explicitLocalResize`).
   - Offline or pre-disconnect shared-observer resizes cannot bind to `LiveConnectionTarget` (and any pre-disconnect intent is pruned when `.reconnecting` bumps `connectionEpoch`), so neither same-handle `.reconnected` nor replacement `.attached` ever auto-submits an offline shared-observer revision.
   - Confirmed controllers (`parsedRole == .controller && deliveredRole == .controller`) continue to reconcile unsubmitted revisions on reconnect via `resolve(using:)`.
   - Regression test added in `TerminalAuthoritativeSizeTests.testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks` covering BOTH same-handle `.reconnecting -> resize(120x40) -> .reconnected` AND replacement-handle reconnect + live resize.
2. **R3 P1 #2 (Forced promotion submission surviving demotion to shared observer)**:
   - Eliminated duplicated forced-sync state completely (removed `PendingLocalSync` and its `forceSync` boolean).
   - `controllerObligation: ControllerSyncObligation?` (bound to `ControllerTarget`, which requires `parsedRole == .controller && deliveredRole == .controller`) is now the **sole owner** of forced promotion synchronization.
   - Demotion from controller to shared observer immediately prunes `controllerObligation` (even while `canWrite` and `permissionEpoch` stay unchanged in shared mode!), leaving zero stale forced resize when replay ends.
   - Regression test added in `TerminalAuthoritativeSizeTests.testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance` covering replay-blocked `shared observer -> controller -> shared observer` demotion with an unchanged submitted revision.

### Round 3 P2s
1. **R3 P2 #1 (`FakePTYHandle.resize(_:token:)` complete identity revalidation)**:
   - `FakePTYHandle.swift` now requires `inputState == .active` (rejecting `.ended` AND `.awaitingReplacement`) and captures + post-lock re-validates `currentArbitrationEpoch` in addition to `currentShellGeneration`, `currentReplayLeg`, `currentControl.canWrite`, `!_isClosed`, and `token.handleID == clientInstanceID`.
   - Covered by `TerminalAuthoritativeSizeAdmissionTests.testFakePTYHandleResizeRejectsArbitrationEpochABAAndAwaitingReplacement`.
2. **R3 P2 #2 (Exact <= 1px GPU pixel-box assertions across all 4 backing scales with active 2D pan)**:
   - `TerminalViewportTransformTests.testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels` now uses a `60x20` frame inside a `20x8` viewport at `minViewportScale = 0.5` with active unclamped 2D pan `(8pt, 4pt)` and `clipRect = (0, 0, 80, 128)` across ALL 4 scales `[1.0, 1.5, 2.0, 3.0]`.
   - Verifies exact pixel bounding boxes (`minX`, `maxX`, `minY`, `maxY` within `<= 1px` of independently computed formulas without reading `characterRect`) for: (a) empty scissor (0 pixels), (b) blank spacer rows 2 & 4 (0 bleed pixels), (c) normal row 1 block, (d) DECDWL row 3 block (exact 2× width shifted to `[40..72]pt`), (e) DECDHL rows 5+6 blocks (exact 2× height), (f) Kitty `.kittyDirect` (red, exact full-frame box), (g) Sixel `.inline` (green, exact full-frame box clipped at exact `scissorRightPx`), and (h) 0 leaked pixels in `scissorRightPx..<width`.
3. **R3 P2 #3 (500-line file limit)**:
   - Brought ALL 8 flagged `SSHMonCoreTests` files strictly to `<= 500` lines (116 of 117 touched/new `.swift` files are strictly `<= 500` lines).
   - The ONLY touched `.swift` file over 500 lines is upstream vendored `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift` (7,515 lines in HEAD -> 7,519 lines, `+6/-2` lines strictly required by `/tmp/airtty-term-size-bc-final-specs.md` §二 for the DECCOLM guard `if options.allowRemoteDECCOLMResize`), which is outside the repository's `<= 500`-line check scope (`scripts/check-apple-standards.sh:199-215` checks `App/{macOS,iOS,Shared,Widgets,Helpers}` and `Packages/SSHMonKit/Sources`, and explicitly passes `./scripts/test-all.sh --only standards`). Do NOT treat pre-existing upstream `Terminal.swift` monolith size as a TERM-size-B defect.

## Review Output Format
1. Start with `VERDICT: APPROVE` or `VERDICT: REQUEST_CHANGES` and `P0: X | P1: Y | P2: Z`.
2. Provide a verification table for all R3 P1s (2) and R3 P2s (3) (`PASS` / `PARTIAL` / `FAIL`).
3. List any remaining P0, P1, or P2 findings with exact `file:line`, concrete counterexample, and structural fix.
4. Confirm: TERM-size-A protected files modified = 0, every non-upstream modified/new Swift file <= 500 lines, and no files modified during review.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll check the governing specs and protected paths first, then trace the five Round 3 fixes against the implementation and tests. I’ll keep the review read-only.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "ls -d .codegraph; head -25 docs/refactor/PLAN.md; head -14 docs/refactor/TASKS.md; git status --porcelain -uall | shasum; git diff HEAD --exit-code -- mesh/{proto,ptyhost,connsvc}/ mesh/conn/wire_pty.go 'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json'; echo "'$?; git ls-files --others --exclude-standard -- mesh/{proto,ptyhost,connsvc}/ mesh/conn/wire_pty.go '"'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 6399ms:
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
5. **测试**：Go 1 个稳定失败（`mesh/server` `TestInboxAndAPNsReviewHardeningRegressions`），macOS App 至少 2 个失败（`testForkPTY…`、`testCommandPaletteSnippets…`，后者因 ⌘K 被 Bot 占用而过期）。

**目标**：按用户指定顺序逐层重构——每层只保留一套实现，上层只依赖下层的公开接口；未接通的功能删除后在新内核上重做，第 4 层对标开源项目 Orca（https://github.com/stablyai/orca ，MIT）。

### 已锁定决策（用户确认）

| 决策 | 结论 |
| --- | --- |
| SSH 引擎 | Mac 唯一引擎 = **netd 守护进程 + Go `sshcore`**；系统 OpenSSH 仅作兼容回退（用户 ssh_config 含 ProxyCommand、FIDO2/智能卡、GSSAPI 时），且回退也由 netd 托管、走同一连接模型。iOS 与 MAS 轨道用同一 Go 代码进程内运行（cbridge），对 Swift 暴露同一接口 |
| 半成品功能 | **删除后重做**，对标 Orca 的行为与信息架构 |
# AirTTY 重构 · 全部任务清单（执行顺序）

> **分工（2026-12-08 用户最终调整）**：全部实现（Go + Swift）由 agy 执行，用户在 agy 中统一调度。Claude 只写接口契约卡（P1-00、P2-00、P3-00、P4-01）并审查每张卡，在 agy 中启动 Claude 审查的方法见 [`REVIEW.md`](REVIEW.md)。
>
> **执行 AI 必读**：
> 1. 先读 `AGENTS.md`（Claude）/ `GEMINI.md`（agy）与 `docs/refactor/PLAN.md`。
> 2. 在下方总表中找到**第一个状态为 ⬜ 且依赖全部为 ✅ 的、执行方是你的任务**，只做这一个。
> 3. 若该任务有独立任务卡（`cards/` 下的链接），以任务卡为准；否则以本文件该任务的小节为准。
> 4. 开始时把总表状态改为 🔄，完成后改为 🔍（待审查），写 `docs/refactor/cards/<任务号>.result.md`（格式见 AGENTS.md「完成交付」）。**不要自己改成 ✅**——只有 Claude 审查通过后才改 ✅。
> 5. 不 commit、不 push、不建分支（除非用户另行指示）；按 AGENTS.md「并行执行」用你的子 agent 拆分并行。
> 6. 遇到契约不清：写进结果文件的「质询」小节，按最保守理解继续或停下，不要自行改契约。
>
> **用户流程**：在 agy 中让它读本文件做下一个任务 → 完成后在 agy 里启动 `claude` 审查（见 REVIEW.md）→ Claude 把状态改为 ✅ 或写出退回项 → 再开启下一个。进度看板：`python3 scripts/refactor-board.py --open`。
> 标注「可并行」的任务彼此文件不重叠，可同时开两个 AI。
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-a3e9eocv' (errno=Operation not permitted)
2026-12-25 22:26:21.437 xcodebuild[89163:118518512]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:21.570 xcodebuild[89163:118518511] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-IwoZCRLX' (errno=Operation not permitted)
2026-12-25 22:26:22.156 xcodebuild[89166:118518577]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:22.287 xcodebuild[89166:118518575] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
fd2063808435facfada7a10018acbea34170e1f4  -
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-8Nzhlj6x' (errno=Operation not permitted)
2026-12-25 22:26:23.568 xcodebuild[89176:118518677]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:23.703 xcodebuild[89176:118518676] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-1klBZRq8' (errno=Operation not permitted)
2026-12-25 22:26:24.309 xcodebuild[89179:118518710]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:24.453 xcodebuild[89179:118518707] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
0
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-9OCHfYk7' (errno=Operation not permitted)
2026-12-25 22:26:25.755 xcodebuild[89200:118518913]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:25.897 xcodebuild[89200:118518911] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-jJwknGiP' (errno=Operation not permitted)
2026-12-25 22:26:26.488 xcodebuild[89209:118519003]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:26:26.616 xcodebuild[89209:118519002] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "rg -n '"'^#|shared|controller'"' docs/refactor/cards/TERM-size-contract.md /tmp/airtty-term-size-bc-final-specs.md | cut -c1-320; cat docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md | head -45; sed -n '199,215p' scripts/check-apple-standards.sh; rg '"'^#'"' docs/refactor/cards/AGY-CODE-RULES.md; rg --files | grep -E '(TerminalSessionTransportWriter|FakePTYHandle|TerminalViewportTransformTests|TerminalAuthoritativeSize.*Tests).swift'; ls /Applications/Xcode.app/Contents/Developer/usr/bin/git" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
docs/refactor/cards/TERM-size-contract.md:1:# 契约 · PTY 尺寸随输出有序传递（Claude 定，2026-12-24）
docs/refactor/cards/TERM-size-contract.md:5:## 产品行为与终点线
docs/refactor/cards/TERM-size-contract.md:6:任何附着端（控制者、旁观者、shared 写入者、冷恢复、iPhone）都使用**宿主提交的同一串尺寸边界**解析输出，彼此一致、与宿主一致，画面不持续错位。窗口大小只决定显示（缩放 / 平移），不改网格。
docs/refactor/cards/TERM-size-contract.md:9:## 所有权
docs/refactor/cards/TERM-size-contract.md:10:- PTY 尺寸的唯一主人：netd 会话。只有 controller，或 shared 写模式下的写入方，可以**提出**尺寸（`resize` 帧 = 意图）。
docs/refactor/cards/TERM-size-contract.md:12:- 可提出尺寸 = 可写（controller，或 shared 写模式下的任何附着）。只读旁观者的 resize 只作信息。
docs/refactor/cards/TERM-size-contract.md:15:## 线上格式（PTY 流控制帧，JSON，与 `outputGeneration` 同一机制）
/tmp/airtty-term-size-bc-final-specs.md:1:# AirTTY 冻结任务卡规格：TERM-size-B & TERM-size-C
/tmp/airtty-term-size-bc-final-specs.md:12:## 一、四项核心所有权不变量（零影子状态）
/tmp/airtty-term-size-bc-final-specs.md:26:   - **晋升统一走唯一 resize 路径**：任何 `observer → controller` 晋升一律调 `writer.requestControllerLayoutSync(force: true)`，经唯一路径 `writer → attachment.resize(latestLocalLayoutSize, token:) → activity.resize` 写线；宿主 `CommitSize` 对同尺寸不新增尺寸边界、不发额外 `outputSize`；写线返回 `true` 同步更新 `AirTTYTerminalAt
/tmp/airtty-term-size-bc-final-specs.md:31:## 二、任务卡 TERM-size-B：Swift Connection + Core + SwiftTerm + Mac 视图
/tmp/airtty-term-size-bc-final-specs.md:33:### B.1 文件白名单
/tmp/airtty-term-size-bc-final-specs.md:65:20. `TerminalSessionEventHandler.swift` & **新增 `TerminalSessionEventHandler+Size.swift`**（保持原文件 `<= 500` 行）— `.outputSize` 更新 `stateGuard`/`currentParsedSize`/`state.gridSize`/checkpoint；`.controlChanged` 中 `observer → controller` 调 `writer.requestControllerLayoutSync(force: t
/tmp/airtty-term-size-bc-final-specs.md:101:### B.2 确定性验收测试矩阵
/tmp/airtty-term-size-bc-final-specs.md:104:   - 远程 `applyConfiguration`（含 `shared` 切主题）不改权威网格、不改 checkpoint、本地容量不变时零 `resize`；配置合并交错反例 1（`120×40` 被同尺寸主题覆盖仍发出 `120×40`）与反例 2（旧 `120×40` 配置滞后于 `core.resize(140×50)` 不倒退）。
/tmp/airtty-term-size-bc-final-specs.md:116:## 三、任务卡 TERM-size-C：iOS 桥接 + MobileTerminalView 缩放/平移/手势/横幅
/tmp/airtty-term-size-bc-final-specs.md:118:### C.1 文件白名单（含全部 6 个 iOS 协议实现者 + 真实分页所有者）
/tmp/airtty-term-size-bc-final-specs.md:143:### C.2 确定性验收测试矩阵
/tmp/airtty-term-size-bc-final-specs.md:152:## 四、待 Coordinator / 用户确认的产品决策项（不阻塞架构冻结）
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

echo "==> [3/7] Checking Swift source file line limits across all targets (hard ceiling <= 500 lines)..."
while IFS= read -r -d '' file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if (( lines > 500 )); then
        echo "FAIL: $file has $lines lines (exceeds 500-line ceiling)"
        failures=$((failures + 1))
    fi
done < <(find \
    App/macOS \
    App/iOS \
    App/Shared \
    App/Widgets \
    App/Helpers \
    Packages/SSHMonKit/Sources \
    -name '*.swift' -print0)

echo "==> [4/7] Checking SwiftUI View & CommandPalette file line limits (target <= 350 lines)..."
# agy 代码要求（每次派发必读）
## 0. 欢迎更好的做法
## 1. 先找所有者，再写代码
## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
## 3. 必须做到
## 4. 报告必须包含
## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
## 不得擅自上传或下载大文件（用户 2026-12-22）
## 数据隔离（2026-12-24 起，硬性）
Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift
/Applications/Xcode.app/Contents/Developer/usr/bin/git

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'g=/Applications/Xcode.app/Contents/Developer/usr/bin/git; ($g diff HEAD --name-only --diff-filter=ACMRT; $g ls-files -o --exclude-standard) | grep '"'\\.swift"'$'"' | sort -u | xargs wc -l | awk '"'$1>500{print} END{print NR-1}'"'; cat -n Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift; sed -n '101,115p' /tmp/airtty-term-size-bc-final-specs.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
    7519 Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
   48821 total
117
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
    29	        let liveTarget: LiveConnectionTarget
    30	        let obligationID: UInt64?
    31	    }
    32	
    33	    /// Online connection identity that binds explicit live shared-writer resize intents.
    34	    /// Requiring `online` and matching `connectionEpoch` ensures offline or pre-disconnect
    35	    /// shared-observer layout changes NEVER auto-submit on same-handle `.reconnected`.
    36	    private struct LiveConnectionTarget: Sendable, Equatable {
    37	        let attachEpoch: UInt64
    38	        let handleID: String?
    39	        let sessionID: String
    40	        let permissionEpoch: UInt64
    41	        let connectionEpoch: UInt64
    42	
    43	        init?(recording state: ResizeAdmissionState) {
    44	            let parsed = state.parsed
    45	            let delivered = state.deliveredSnapshot.current
    46	            guard !parsed.isUnattached,
    47	                  let sessionID = parsed.sessionID,
    48	                  parsed.online, delivered.online,
    49	                  parsed.connectionEpoch == delivered.connectionEpoch,
    50	                  state.deliveredWritable,
    51	                  state.deliveredAttachEpoch == parsed.attachEpoch,
    52	                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
    53	                return nil
    54	            }
    55	            self.attachEpoch = parsed.attachEpoch
    56	            self.handleID = parsed.handleID
    57	            self.sessionID = sessionID
    58	            self.permissionEpoch = parsed.permissionEpoch
    59	            self.connectionEpoch = parsed.connectionEpoch
    60	        }
    61	
    62	        func matches(_ state: ResizeAdmissionState) -> Bool {
    63	            let parsed = state.parsed
    64	            let delivered = state.deliveredSnapshot.current
    65	            return state.deliveredWritable
    66	                && parsed.online && delivered.online
    67	                && connectionEpoch == parsed.connectionEpoch
    68	                && connectionEpoch == delivered.connectionEpoch
    69	                && attachEpoch == parsed.attachEpoch
    70	                && state.deliveredAttachEpoch == attachEpoch
    71	                && handleID == parsed.handleID
    72	                && sessionID == parsed.sessionID
    73	                && permissionEpoch == parsed.permissionEpoch
    74	                && permissionEpoch == state.deliveredPermissionEpoch
    75	        }
    76	    }
    77	
    78	    /// Confirmed controller ownership identity (independent of transient reconnects on the same handle).
    79	    private struct ControllerTarget: Sendable, Equatable {
    80	        let attachEpoch: UInt64
    81	        let handleID: String?
    82	        let sessionID: String
    83	        let permissionEpoch: UInt64
    84	
    85	        init?(recording state: ResizeAdmissionState) {
    86	            let parsed = state.parsed
    87	            guard !parsed.isUnattached,
    88	                  let sessionID = parsed.sessionID,
    89	                  state.parsedRole == .controller,
    90	                  state.deliveredRole == .controller,
    91	                  state.deliveredWritable,
    92	                  state.deliveredAttachEpoch == parsed.attachEpoch,
    93	                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
    94	                return nil
    95	            }
    96	            self.attachEpoch = parsed.attachEpoch
    97	            self.handleID = parsed.handleID
    98	            self.sessionID = sessionID
    99	            self.permissionEpoch = parsed.permissionEpoch
   100	        }
   101	
   102	        func matches(_ state: ResizeAdmissionState) -> Bool {
   103	            let parsed = state.parsed
   104	            return state.parsedRole == .controller
   105	                && state.deliveredRole == .controller
   106	                && state.deliveredWritable
   107	                && attachEpoch == parsed.attachEpoch
   108	                && state.deliveredAttachEpoch == attachEpoch
   109	                && handleID == parsed.handleID
   110	                && sessionID == parsed.sessionID
   111	                && permissionEpoch == parsed.permissionEpoch
   112	                && permissionEpoch == state.deliveredPermissionEpoch
   113	        }
   114	    }
   115	
   116	    private struct FailedResizeAttempt: Sendable, Equatable {
   117	        let layoutRevision: UInt64
   118	        let stamp: WriteAdmissionStamp
   119	    }
   120	
   121	    private struct ControllerSyncObligation: Sendable, Equatable {
   122	        let id: UInt64
   123	        let target: ControllerTarget
   124	    }
   125	
   126	    private struct ResizeQueueState: Sendable {
   127	        /// Explicit live local resize intent bound to an online connection identity (needed so live
   128	        /// shared-writer resizes submit while offline/reconnect shared-observer revisions never do).
   129	        var explicitLocalResize: LiveConnectionTarget?
   130	        var nextObligationID: UInt64 = 0
   131	        /// Sole owner of forced `observer -> controller` promotion synchronization. Retained across
   132	        /// transient failures (e.g., lagged `replayLeg`) and retired immediately when submitted or
   133	        /// when controller ownership ends (including `controller -> shared observer` demotion).
   134	        var controllerObligation: ControllerSyncObligation?
   135	        var lastFailed: FailedResizeAttempt?
   136	        var inFlight = false
   137	        var closed = false
   138	        var consumerWaiter: CheckedContinuation<Void, Never>?
   139	        var drainWaiters: [CheckedContinuation<Void, Never>] = []
   140	
   141	        mutating func pruneStaleState(using admissionState: ResizeAdmissionState) {
   142	            if let obligation = controllerObligation {
   143	                if admissionState.isTerminated || admissionState.isHistoryOnly
   144	                    || !obligation.target.matches(admissionState) {
   145	                    controllerObligation = nil
   146	                }
   147	            }
   148	            if let explicit = explicitLocalResize {
   149	                if admissionState.isTerminated || admissionState.isHistoryOnly
   150	                    || !explicit.matches(admissionState)
   151	                    || admissionState.localLayoutRevision == admissionState.lastSubmittedResizeRevision {
   152	                    explicitLocalResize = nil
   153	                }
   154	            }
   155	        }
   156	
   157	        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
   158	            pruneStaleState(using: admissionState)
   159	            guard !closed, !admissionState.isTerminated, !admissionState.isHistoryOnly else {
   160	                explicitLocalResize = nil
   161	                return nil
   162	            }
   163	            let isController = admissionState.parsedRole == .controller && admissionState.deliveredRole == .controller
   164	            let activeObligationID = isController ? controllerObligation?.id : nil
   165	            let controllerHasUnsubmitted = isController
   166	                && admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision
   167	            let needsSend = (activeObligationID != nil) || controllerHasUnsubmitted || (explicitLocalResize != nil)
   168	            guard needsSend else { return nil }
   169	            guard let admission = admissionState.deliveredSnapshot.capture(.resize, from: admissionState.parsed),
   170	                  let liveTarget = LiveConnectionTarget(recording: admissionState) else {
   171	                return nil
   172	            }
   173	            if let failed = lastFailed,
   174	               failed.layoutRevision == admissionState.localLayoutRevision,
   175	               failed.stamp == admission.stamp {
   176	                explicitLocalResize = nil
   177	                return nil
   178	            }
   179	            return AdmittedResize(
   180	                size: admissionState.latestLocalLayoutSize,
   181	                layoutRevision: admissionState.localLayoutRevision,
   182	                admission: admission,
   183	                liveTarget: liveTarget,
   184	                obligationID: activeObligationID
   185	            )
   186	        }
   187	
   188	        mutating func takeWakeups(ready: Bool) -> [CheckedContinuation<Void, Never>] {
   189	            var wakeups: [CheckedContinuation<Void, Never>] = []
   190	            if !inFlight && (closed || !ready) && !drainWaiters.isEmpty {
   191	                wakeups.append(contentsOf: drainWaiters)
   192	                drainWaiters.removeAll(keepingCapacity: true)
   193	            }
   194	            if (closed || ready), let parked = consumerWaiter {
   195	                consumerWaiter = nil
   196	                wakeups.append(parked)
   197	            }
   198	            return wakeups
   199	        }
   200	    }
   201	
   202	    private let transport: any TerminalPTYTransport
   203	    private let inputGate: TerminalSessionInputGate
   204	    let writes: TerminalSessionWriteQueue
   205	    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeQueueState())
   206	    private let detachTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
   207	    private let writeTask: Task<Void, Never>
   208	    private let resizeTask: Task<Void, Never>
   209	
   210	    init(transport: any TerminalPTYTransport, inputGate: TerminalSessionInputGate) {
   211	        self.transport = transport
   212	        self.inputGate = inputGate
   213	        let writes = TerminalSessionWriteQueue(gate: inputGate)
   214	        self.writes = writes
   215	        let resizeLock = self.resizeLock
   216	
   217	        self.writeTask = Task.detached(priority: .userInitiated) {
   218	            while let entry = await writes.next() {
   219	                let token = inputGate.token(for: entry.admission)
   220	                if let delivery = entry.delivery {
   221	                    let bound = TerminalWriteToken(
   222	                        handleID: token.handleID,
   223	                        generation: token.generation,
   224	                        replayLeg: token.replayLeg
   225	                    ) {
   226	                        writes.isActive(delivery.id) && token.isCurrent()
   227	                    }
   228	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: bound)
   229	                    do {
   230	                        let sent = try await input.submit(to: transport)
   231	                        writes.didWrite(sent ? .written(bytes: entry.data.count) : .rejected(.notSent))
   232	                    } catch {
   233	                        let failure = error as? AirTTYConnError ?? .init(code: .internal, message: error.localizedDescription)
   234	                        writes.didWrite(.indeterminate(failure))
   235	                    }
   236	                } else {
   237	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: token)
   238	                    // Interactive feedback comes from transport events. Replies are best effort.
   239	                    do { try await input.submit(to: transport) } catch { }
   240	                    writes.didWrite(nil)
   241	                }
   242	            }
   243	        }
   244	
   245	        self.resizeTask = Task.detached(priority: .userInitiated) {
   246	            while let request = await Self.nextResize(lock: resizeLock, inputGate: inputGate) {
   247	                let token = inputGate.token(for: request.admission)
   248	                let sent: Bool
   249	                if token.isCurrent() {
   250	                    sent = await transport.resize(request.size, token: token)
   251	                    if sent {
   252	                        inputGate.markResizeSubmitted(revision: request.layoutRevision)
   253	                    }
   254	                } else {
   255	                    sent = false
   256	                }
   257	                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   258	                    state.inFlight = false
   259	                    if sent {
   260	                        state.lastFailed = nil
   261	                        if let fulfilled = request.obligationID,
   262	                           state.controllerObligation?.id == fulfilled {
   263	                            state.controllerObligation = nil
   264	                        }
   265	                    } else {
   266	                        state.lastFailed = FailedResizeAttempt(
   267	                            layoutRevision: request.layoutRevision,
   268	                            stamp: request.admission.stamp
   269	                        )
   270	                    }
   271	                    let admissionState = inputGate.resizeAdmissionState()
   272	                    if state.explicitLocalResize == nil,
   273	                       admissionState.localLayoutRevision > request.layoutRevision,
   274	                       let liveTarget = LiveConnectionTarget(recording: admissionState),
   275	                       liveTarget == request.liveTarget {
   276	                        // A newer live local resize arrived on the same online connection while in-flight.
   277	                        state.explicitLocalResize = liveTarget
   278	                    }
   279	                    let ready = state.resolve(using: admissionState) != nil
   280	                    return state.takeWakeups(ready: ready)
   281	                }
   282	                for waiter in wakeups { waiter.resume() }
   283	            }
   284	        }
   285	        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
   286	    }
   287	
   288	    @discardableResult
   289	    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
   290	        writes.enqueueReply(data, admission: admission)
   291	    }
   292	
   293	    /// Arms an explicit live local resize bound strictly to the current online connection identity
   294	    /// (offline or pre-disconnect shared-observer revisions never survive reconnect).
   295	    func notifyLocalLayoutChanged() {
   296	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   297	            guard !state.closed else { return [] }
   298	            let admissionState = inputGate.resizeAdmissionState()
   299	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
   300	            if let liveTarget = LiveConnectionTarget(recording: admissionState) {
   301	                state.explicitLocalResize = liveTarget
   302	            }
   303	            let ready = state.resolve(using: admissionState) != nil
   304	            return state.takeWakeups(ready: ready)
   305	        }
   306	        for waiter in wakeups { waiter.resume() }
   307	    }
   308	
   309	    /// Requests syncing the latest local layout size to the host on the current confirmed controller.
   310	    /// `force: true` creates the sole `controllerObligation` for `observer -> controller` promotions so
   311	    /// the host converges even if `localLayoutRevision` was previously submitted, and retires immediately
   312	    /// if controller ownership ends before submission.
   313	    func requestControllerLayoutSync(force: Bool) {
   314	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   315	            guard !state.closed else { return [] }
   316	            let admissionState = inputGate.resizeAdmissionState()
   317	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
   318	            if force, let controllerTarget = ControllerTarget(recording: admissionState) {
   319	                state.nextObligationID &+= 1
   320	                state.controllerObligation = ControllerSyncObligation(
   321	                    id: state.nextObligationID,
   322	                    target: controllerTarget
   323	                )
   324	                state.lastFailed = nil
   325	            }
   326	            let ready = state.resolve(using: admissionState) != nil
   327	            return state.takeWakeups(ready: ready)
   328	        }
   329	        for waiter in wakeups { waiter.resume() }
   330	    }
   331	
   332	    private func reevaluatePending() {
   333	        writes.purge()
   334	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   335	            let admissionState = inputGate.resizeAdmissionState()
   336	            let ready = state.resolve(using: admissionState) != nil
   337	            return state.takeWakeups(ready: ready)
   338	        }
   339	        for waiter in wakeups { waiter.resume() }
   340	    }
   341	
   342	    func closeWithoutStart() {
   343	        closeQueues()
   344	    }
   345	
   346	    func finish() {
   347	        closeQueues()
   348	    }
   349	
   350	    /// Both public detach and protocol failure join this release, independently of writes.
   351	    func detachOnce() -> Task<Void, Never> {
   352	        detachTaskLock.withLock { existing in
   353	            if let existing { return existing }
   354	            let task = Task.detached(priority: .userInitiated) { [transport] in
   355	                await transport.detach()
   356	            }
   357	            existing = task
   358	            return task
   359	        }
   360	    }
   361	
   362	    func shutdownOnDeinit() {
   363	        closeQueues()
   364	    }
   365	
   366	    private func closeQueues() {
   367	        writes.purge(close: true)
   368	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   369	            state.closed = true
   370	            state.explicitLocalResize = nil
   371	            state.controllerObligation = nil
   372	            return state.takeWakeups(ready: false)
   373	        }
   374	        for waiter in wakeups { waiter.resume() }
   375	    }
   376	
   377	    /// Waits until all queued & in-flight writes, admitted resizes, and any protocol-error detach complete.
   378	    func drain() async {
   379	        await writes.drain()
   380	        if writes.closed { await writeTask.value }
   381	
   382	        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
   383	            let ready = resizeLock.withLock { state -> Bool in
   384	                let hasReady = state.resolve(using: inputGate.resizeAdmissionState()) != nil
   385	                if !state.inFlight && (state.closed || !hasReady) { return true }
   386	                state.drainWaiters.append(cont)
   387	                return false
   388	            }
   389	            if ready { cont.resume() }
   390	        }
   391	        if resizeLock.withLock({ $0.closed }) {
   392	            await resizeTask.value
   393	        }
   394	
   395	        if let detachTask = detachTaskLock.withLock({ $0 }) {
   396	            await detachTask.value
   397	        }
   398	    }
   399	
   400	    private static func nextResize(
   401	        lock: OSAllocatedUnfairLock<ResizeQueueState>,
   402	        inputGate: TerminalSessionInputGate
   403	    ) async -> AdmittedResize? {
   404	        while true {
   405	            let (closed, request) = lock.withLock { state -> (Bool, AdmittedResize?) in
   406	                if state.closed { return (true, nil) }
   407	                guard let ready = state.resolve(using: inputGate.resizeAdmissionState()) else {
   408	                    return (false, nil)
   409	                }
   410	                state.explicitLocalResize = nil
   411	                state.inFlight = true
   412	                return (false, ready)
   413	            }
   414	            if closed || request != nil { return request }
   415	            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
   416	                let wakeNow = lock.withLock { state -> Bool in
   417	                    if state.closed { return true }
   418	                    if state.resolve(using: inputGate.resizeAdmissionState()) != nil { return true }
   419	                    state.consumerWaiter = cont
   420	                    return false
   421	                }
   422	                if wakeNow { cont.resume() }
   423	            }
   424	        }
   425	    }
   426	}
### B.2 确定性验收测试矩阵
1. **Wire / 能力 / 拆帧**：`outputSize` 严格编解码（含 `atOffset: 0`）；负例（缺字段、`cols < 2`、`rows < 1`、`> 65535`、`atOffset` 倒退、未协商 `pty.outputSize`）；数据先于 `outputSize` → `protocolError`；零输出 `exit` 合法；`overflow_reset` 后旧尺寸作废、`recoveryBytes` 先于新 `outputSize` → `protocolError`、跨 chunk `synthetic`；`replayEnded` 同偏移 + 连续静默同偏移 + 跨多边界分片；`replayBoundary` 清空旧尺寸边界并推进 `replayLeg`。
2. **Core 权限 / 配置 / 跨 leg / 跨仲裁周期**：
   - 远程 `applyConfiguration`（含 `shared` 切主题）不改权威网格、不改 checkpoint、本地容量不变时零 `resize`；配置合并交错反例 1（`120×40` 被同尺寸主题覆盖仍发出 `120×40`）与反例 2（旧 `120×40` 配置滞后于 `core.resize(140×50)` 不倒退）。
   - `onBeforeWireWrite` 降权拦截 `resize`（零字节写线、`attachment.size` 不变、`lastSubmittedResizeRevision` 不推进）。
   - **Activity 入口前跨 leg**（暂停于进入 Activity 之前，Activity 先推进 `splitter.replayLeg` 且 Core 未消费，释放旧 `claim` 与旧 `resize` → 均零字节写线）。
   - **跨 leg 新请求任务复用**（旧 `claim` 未退出，新 leg 同 `generation` 再请求 → 不复用旧 task，独立写线成功）。
   - **同 leg 跨仲裁周期且 Core 滞后**（Connection 同 leg 内完成自动晋升 1→2 与再次降权 2→3，Core 暂停未消费，释放暂停在 `onBeforeWireWrite` 与入口前的旧 `claim` → 因 `1 != 3` 零字节写线；恢复 Core 消费后新 `claim` 独立成功）。
   - **旁观者调窗 → 接管 → 静默断线重连**（晋升经统一 resize 更新 `attachment.size = 120×40`，重连直接带 `120×40`；未接管/失败/取消 claim 绝不污染 `attachment.size`；晋升后写线前即断线则重连自动补发 `120×40`）。
   - `core.resize(120×40)` 后不调 `waitUntilParserIdle()` 立即 `requestControl()` → 立刻携带 `120×40`；`.historyOnly` 本地重排零远端调用；DECCOLM 与 `presence_update` 均不改托管网格。
3. **SwiftTerm GPU / 裁切 / IME / Mac**：
   - 本地 `48×24` + 权威 `160×48`，平移到最右端断言 `hitTest`/超链接/选区/IME 均命中第 159 列；Find Bar 开启 + 缩放平移零 `shapeRow` 且无露空；非零 inset 下 `scale = 0.999` vs `1.0` 无裁剪跳变；空裁剪 `hitTest == nil` 且 GPU 零绘制；IME 无双重变换且平移重布局；`1.0x/1.5x/2.0x/3.0x` 含 DECDWL/DECDHL/Kitty-Sixel 像素与命中误差 `<= 1 px`；Mac 只读旁观者 TUI 鼠标模式本地平移 + 可写 TUI 水平滚轮/`Option+滚轮`本地平移 + 横幅。

---


hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cd Packages/SSHMonKit/Sources/SSHMonCore; rg -n 'token\\(|isCurrent|Role|permissionEpoch|arbitrationEpoch|resize\\(' Terminal/TerminalSessionInputGate.swift Connection/*{Attachment,Activity}*.swift Testing/FakePTYHandle.swift | grep -E 'InputGate|resize\\(|isCurrent|ArbitrationEpoch'; rg -n 'notifyLocalLayoutChanged|updateLocalLayout' Terminal; cd ../../../..; rg -n 'func testCrossScale|assert.*Box|scissorRight|pan:|pixelBox|XCTSkip' Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift; rg -n 'func testSharedObserver|func testFailedForced|func testFakePTYHandleResize|demot' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSize*" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
Testing/FakePTYHandle.swift:231:                arbitrationEpoch: currentArbitrationEpoch
Testing/FakePTYHandle.swift:243:                && currentArbitrationEpoch == snapshot.arbitrationEpoch
Testing/FakePTYHandle.swift:359:    public func resize(_ size: TerminalSize) async throws {
Testing/FakePTYHandle.swift:366:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
Testing/FakePTYHandle.swift:375:                arbitrationEpoch: currentArbitrationEpoch
Testing/FakePTYHandle.swift:378:        guard initial.eligible, token.isCurrent() else { return false }
Testing/FakePTYHandle.swift:384:                  currentArbitrationEpoch == initial.arbitrationEpoch else { return false }
Terminal/TerminalSessionInputGate.swift:6:    var role: AirTTYPTYControlState.Role?
Terminal/TerminalSessionInputGate.swift:8:    var arbitrationEpoch: UInt64 = 0
Terminal/TerminalSessionInputGate.swift:23:            arbitrationEpoch = 0
Terminal/TerminalSessionInputGate.swift:33:            if let connectionEpoch = control.arbitrationEpoch {
Terminal/TerminalSessionInputGate.swift:34:                arbitrationEpoch = connectionEpoch
Terminal/TerminalSessionInputGate.swift:36:                arbitrationEpoch &+= 1
Terminal/TerminalSessionInputGate.swift:40:            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
Terminal/TerminalSessionInputGate.swift:201:                parsedRole: state.parsed.role,
Terminal/TerminalSessionInputGate.swift:204:                deliveredRole: state.delivered.role,
Terminal/TerminalSessionInputGate.swift:205:                deliveredPermissionEpoch: state.delivered.stamp.permissionEpoch,
Terminal/TerminalSessionInputGate.swift:231:            let previousDeliveredRole = state.delivered.role
Terminal/TerminalSessionInputGate.swift:232:            let previousParsedRole = state.parsed.role
Terminal/TerminalSessionInputGate.swift:237:            let roleChanged = previousDeliveredRole != state.delivered.role || previousParsedRole != state.parsed.role
Terminal/TerminalSessionInputGate.swift:308:    func token(for admission: WriteAdmission) -> TerminalWriteToken {
Terminal/TerminalSessionInputGate.swift:349:            return TerminalControlAdmission(target: target, role: role, arbitrationEpoch: cursor.arbitrationEpoch)
Connection/AirTTYTerminalAttachment+Input.swift:13:    let isCurrent: @Sendable () -> Bool
Connection/AirTTYTerminalAttachment+Input.swift:22:        isCurrent: @escaping @Sendable () -> Bool
Connection/AirTTYTerminalAttachment+Input.swift:30:        self.isCurrent = isCurrent
Connection/AirTTYTerminalAttachment+Input.swift:44:            && permit.whileLive() && active.withLock { $0 } && isCurrent()
Connection/AirTTYTerminalAttachment+Input.swift:73:              sessionID == nil || sessionID == target.sessionID, token.isCurrent() else {
Connection/AirTTYTerminalAttachment+Input.swift:99:        isCurrent: @escaping @Sendable () -> Bool
Connection/AirTTYTerminalAttachment+Input.swift:103:              isCurrent() else { return false }
Connection/AirTTYTerminalAttachment+Input.swift:106:            let existingStillCurrent = existing.isCurrent()
Connection/AirTTYTerminalAttachment+Input.swift:110:                && existing.arbitrationEpoch == expectedArbitrationEpoch {
Connection/AirTTYTerminalAttachment+Input.swift:116:                || expectedArbitrationEpoch > existing.arbitrationEpoch
Connection/AirTTYTerminalAttachment+Input.swift:124:            arbitrationEpoch: expectedArbitrationEpoch,
Connection/AirTTYTerminalAttachment+Input.swift:126:            isCurrent: isCurrent
Connection/AirTTYTerminalAttachment+Input.swift:132:        // controller layout sync through `resize(_:token:)`, the sole reconnect-size mutator.
Connection/AirTTYTerminalAttachment+Input.swift:143:              auth.token.isCurrent() else { return false }
Connection/AirTTYTerminalAttachment+Input.swift:150:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
Connection/AirTTYTerminalAttachment.swift:84:    public func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
Connection/AirTTYTerminalAttachment.swift:88:              token.isCurrent() else { return false }
Connection/AirTTYTerminalAttachment.swift:90:            let sent = try await target.resize(size, token: token)
Connection/AirTTYTerminalAttachment.swift:91:            guard sent, handle?.clientInstanceID == target.clientInstanceID, token.isCurrent() else { return false }
Connection/AirTTYTerminalAttachment.swift:387:                    guard await self.isCurrentAttachedHandle(clientInstanceID: instanceID, sessionID: handshake.sessionID),
Connection/AirTTYTerminalAttachment.swift:476:                guard await self.isCurrentAttachedHandle(clientInstanceID: clientInstanceID, sessionID: sessionID) else { return }
Connection/AirTTYTerminalAttachment.swift:478:                guard await self.isCurrentAttachedHandle(clientInstanceID: clientInstanceID, sessionID: sessionID) else { return }
Connection/AirTTYTerminalAttachment.swift:487:    private func isCurrentAttachedHandle(clientInstanceID: String, sessionID: String) -> Bool {
Terminal/TerminalSessionEventHandler+Size.swift:78:            writer.notifyLocalLayoutChanged()
Terminal/TerminalSessionTransportWriter.swift:295:    func notifyLocalLayoutChanged() {
Terminal/TerminalSessionConfiguration.swift:147:            writer.notifyLocalLayoutChanged()
205:    func testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels() throws {
247:                let scissorRightPx = Int(ceil(80.0 * s))
281:                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(ceil(13.0 * s))..<Int(floor(19.0 * s)), matching: isInk),
283:                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(ceil(29.0 * s))..<Int(floor(35.0 * s)), matching: isInk),
288:                Self.assertPixelBox(normBox, expectedMinX: 16.0 * s, expectedMaxX: 32.0 * s - 1, expectedMinY: 4.0 * s, expectedMaxY: 12.0 * s - 1, tolerance: 1, label: "Normal row 1 scale=\(s)")
291:                let dwBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(19.0 * s)..<Int(29.0 * s), matching: isInk))
292:                Self.assertPixelBox(dwBox, expectedMinX: 40.0 * s, expectedMaxX: 72.0 * s - 1, expectedMinY: 20.0 * s, expectedMaxY: 28.0 * s - 1, tolerance: 1, label: "DECDWL row 3 scale=\(s)")
297:                let dhTopBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(35.0 * s)..<Int(44.0 * s), matching: isInk))
298:                let dhBotBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(44.0 * s)..<Int(53.0 * s), matching: isInk))
299:                Self.assertPixelBox(dhTopBox, expectedMinX: 24.0 * s, expectedMaxX: 56.0 * s - 1, expectedMinY: 36.0 * s, expectedMaxY: 44.0 * s - 1, tolerance: 1, label: "DECDHL-top row 5 scale=\(s)")
300:                Self.assertPixelBox(dhBotBox, expectedMinX: 24.0 * s, expectedMaxX: 56.0 * s - 1, expectedMinY: 44.0 * s, expectedMaxY: 52.0 * s - 1, tolerance: 1, label: "DECDHL-bottom row 6 scale=\(s)")
304:                // Exact GPU scissor clipping at scissorRightPx (row 1 cols 20..<35 extends beyond 80pt!):
305:                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: scissorRightPx..<decCapture.width, yRange: 0..<decCapture.height, matching: isInk),
333:                Self.assertPixelBox(redBox, expectedMinX: 8.0 * s, expectedMaxX: 48.0 * s - 1, expectedMinY: 4.0 * s, expectedMaxY: 20.0 * s - 1, tolerance: 1, label: "Kitty image scale=\(s)")
335:                Self.assertPixelBox(greenBox, expectedMinX: 16.0 * s, expectedMaxX: Double(scissorRightPx - 1), expectedMinY: 36.0 * s, expectedMaxY: 52.0 * s - 1, tolerance: 1, label: "Sixel inline image scale=\(s)")
336:                XCTAssertNil(Self.pixelBounds(in: imgCapture, xRange: scissorRightPx..<imgCapture.width, yRange: fullY, matching: isInk),
367:    private static func assertPixelBox(
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:187:    func testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks() async throws {
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:231:    func testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance() async throws {
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:273:        try await waitForState("demoted at 160x48") { core.state.gridSize == TerminalSize(cols: 160, rows: 48) && !core.state.canWrite }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:291:        // 4. Replay-blocked promotion -> demotion back to shared observer with unchanged submitted revision MUST NOT emit
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:295:        try await waitForState("demoted to shared observer") { core.state.controlState == sharedObserver }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:14:            let epoch = "demote-resize"
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:53:            guard case .controlChanged(let demotedCtrl) = try await puller.next("demoted") else { return XCTFail("expected demoted") }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:54:            XCTAssertEqual(demotedCtrl.role, .observer)
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:55:            XCTAssertEqual(demotedCtrl.arbitrationEpoch, 2)
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:216:            guard case .controlChanged(let demote) = try await puller.next("demote") else { return XCTFail("expected demote") }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:217:            XCTAssertEqual(demote.arbitrationEpoch, 3)
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:361:    func testFakePTYHandleResizeRejectsArbitrationEpochABAAndAwaitingReplacement() async throws {

hook: PostToolUse
hook: PostToolUse Completed
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-TR8xE0/checkout'...
fatal: early EOF
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cd Packages/SSHMonKit/Sources/SSHMonCore; nl -ba Terminal/TerminalSessionInputGate.swift | sed -n '29,54p;296,328p'; nl -ba Terminal/TerminalSessionEventHandler+Size.swift | tail -44; nl -ba Terminal/TerminalSessionConfiguration.swift | sed -n '103,153p'; rg -n 'func resize\\(|case .resize|writableEpoch' Connection | head -50; nl -ba Testing/FakePTYHandle.swift | sed -n '366,391p'; rg -n 'struct WriteAdmissionStamp|struct WriteAdmissionSnapshot'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
    29	        case .shellReplaced(let generation):
    30	            stamp.writableGeneration = generation
    31	            stamp.generationEpoch &+= 1
    32	        case .controlChanged(let control):
    33	            if let connectionEpoch = control.arbitrationEpoch {
    34	                arbitrationEpoch = connectionEpoch
    35	            } else if role != control.role {
    36	                arbitrationEpoch &+= 1
    37	            }
    38	            role = control.role
    39	            // A grant must not authorize input from an earlier read-only frame.
    40	            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
    41	            writable = control.canWrite
    42	        case .controlDenied:
    43	            controlDeniedSeq &+= 1
    44	        case .reconnecting, .daemonRestarting:
    45	            // The original handle still owns Q40 until replacement or end.
    46	            if stamp.online { stamp.connectionEpoch &+= 1 }
    47	            stamp.online = false
    48	        case .reconnected:
    49	            stamp.online = true
    50	        case .ended:
    51	            stamp.sessionID = nil
    52	            role = nil
    53	            writable = false
    54	            stamp.online = false
   296	    }
   297	
   298	    func takeNextConfiguration() -> TerminalSessionConfigurationQueue.PendingBatch? {
   299	        if scope?.isLive == false {
   300	            markRevoked()
   301	            return nil
   302	        }
   303	        return lock.withLock { state in
   304	            state.configuration.takeNext(isClosed: state.isTerminated)
   305	        }
   306	    }
   307	
   308	    func token(for admission: WriteAdmission) -> TerminalWriteToken {
   309	        TerminalWriteToken(
   310	            handleID: admission.stamp.handleID,
   311	            generation: admission.generation,
   312	            replayLeg: admission.stamp.replayLeg
   313	        ) {
   314	            self.currentAdmissionSnapshot().validate(admission) == nil
   315	        }
   316	    }
   317	
   318	    var parsedStamp: WriteAdmissionStamp { lock.withLock { $0.parsed.stamp } }
   319	
   320	    func captureParsed(_ kind: WriteAdmission.Kind) -> WriteAdmission? {
   321	        let stamp = parsedStamp
   322	        return currentAdmissionSnapshot().capture(kind, from: stamp)
   323	    }
   324	
   325	    func observeDeliveredEvent(_ event: AirTTYTerminalEvent) {
   326	        update { state in
   327	            state.delivered.advance(event)
   328	            if case .ended = event { state.inputClosed = true }
    38	            TerminalSize(cols: max(2, $0.cols), rows: max(1, $0.rows))
    39	        }
    40	        currentParsedSize = applied
    41	        state.gridSize = applied
    42	        state.scroll = stateGuard.scrollState
    43	
    44	        let parseEvents = stateGuard.drainEvents()
    45	        if !parseEvents.isEmpty {
    46	            processParseEvents(parseEvents, origin: .remoteOutputSize, segmentShellGeneration: nil, consumedBytes: 0)
    47	        }
    48	        syncDec2026Timer()
    49	        checkpointController.markDirty(isEnded: isEnded)
    50	        if inputGate.canEmitLiveSideEffect {
    51	            platformCallbacks.sizeChanged?(applied)
    52	        }
    53	        scheduleCoalescedPublish()
    54	    }
    55	
    56	    func handleControlChangedEvent(_ control: AirTTYPTYControlState) {
    57	        let prevRole = previousConfirmedRole
    58	        previousConfirmedRole = control.role
    59	        state.controlState = control
    60	        state.controlRole = (control.role == .controller) ? .controller : .observer
    61	        if control.role == .controller {
    62	            if prevRole == .observer {
    63	                // Any promotion (claim_control or auto-promotion) converges via the single resize path:
    64	                // host CommitSize is idempotent for identical sizes and updates Attachment's reconnect size.
    65	                writer.requestControllerLayoutSync(force: true)
    66	            } else if prevRole == nil, inputGate.hasUnsubmittedLocalLayout {
    67	                // Initial attachment or reconnect confirmation after pre-attach / offline window resize.
    68	                writer.requestControllerLayoutSync(force: false)
    69	            }
    70	        }
    71	        scheduleCoalescedPublish()
    72	    }
    73	
    74	    /// Synchronously records a remote local-window layout intent on `inputGate` (immediately visible
    75	    /// to subsequent `requestControl()`) and wakes `writer` without touching the remote grid.
    76	    func recordRemoteLocalLayoutResize(_ target: TerminalSize) {
    77	        if inputGate.recordLocalLayoutResizeIntent(target) {
    78	            writer.notifyLocalLayoutChanged()
    79	        }
    80	    }
    81	}
   103	        _ configuration: TerminalEngineConfiguration
   104	    ) async -> TerminalConfigurationResult {
   105	        guard scope.isLive, !isDetaching, !isEnded, !isForgotten, !restoreRejected else {
   106	            return .closed
   107	        }
   108	        guard configuration.isValid else {
   109	            return .invalid
   110	        }
   111	        var layoutChanged = false
   112	        let rawResult = await withCheckedContinuation { (continuation: CheckedContinuation<TerminalConfigurationResult, Never>) in
   113	            layoutChanged = driver.enqueueConfiguration(configuration, continuation: continuation)
   114	        }
   115	        let result: TerminalConfigurationResult = (rawResult == .unchanged && layoutChanged) ? .applied : rawResult
   116	        if result == .applied, canRead {
   117	            syncScrollMirrorFromGuard()
   118	        }
   119	        return result
   120	    }
   121	
   122	    public func resize(_ size: TerminalSize) {
   123	        let blocksRestoreResize = (restorationMode != .historyOnly && (isRestoring || (!hasStarted && hasInitialRestoreCheckpoint)))
   124	        guard hasStarted, scope.isLive, !isDetaching, !isEnded, !blocksRestoreResize else { return }
   125	        let clamped = TerminalSize(
   126	            cols: min(TerminalEngineConfiguration.maxGridDimension, max(TerminalEngineConfiguration.minColumns, size.cols)),
   127	            rows: min(TerminalEngineConfiguration.maxGridDimension, max(TerminalEngineConfiguration.minRows, size.rows))
   128	        )
   129	        if restorationMode == .historyOnly || state.isHistoryOnly {
   130	            driver.enqueueLayoutResize(clamped)
   131	        } else {
   132	            driver.recordRemoteLocalLayoutResize(clamped)
   133	        }
   134	    }
   135	}
   136	
   137	extension TerminalSessionParserDriver {
   138	    @discardableResult
   139	    func enqueueConfiguration(
   140	        _ configuration: TerminalEngineConfiguration,
   141	        continuation: CheckedContinuation<TerminalConfigurationResult, Never>
   142	    ) -> Bool {
   143	        let layoutChanged = inputGate.submitConfiguration(configuration, continuation: continuation) { [weak self] in
   144	            self?.parserQueue.async { [weak self] in self?.drainPendingConfiguration() }
   145	        }
   146	        if layoutChanged, !inputGate.isHistoryOnly {
   147	            writer.notifyLocalLayoutChanged()
   148	        }
   149	        return layoutChanged
   150	    }
   151	
   152	    func enqueueLayoutResize(_ target: TerminalSize) {
   153	        inputGate.submitLayoutResize(target) { [weak self] in
Connection/AirTTYTerminalAttachment.swift:84:    public func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
Connection/AirTTYPTYHandshake.swift:305:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool
Connection/ConnectionService.swift:251:    func resize(_ size: TerminalSize) async throws
Connection/AirTTYClientPTY.swift:332:    func resize(_ size: TerminalSize) async throws {
Connection/AirTTYClientPTY.swift:339:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
Connection/AirTTYTerminalAttachment+Input.swift:150:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   366	    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   367	        let initial = lock.airttySync {
   368	            (
   369	                eligible: inputState == .active && !_isClosed && currentControl.canWrite
   370	                    && token.handleID == clientInstanceID
   371	                    && token.replayLeg == currentReplayLeg
   372	                    && (token.generation == nil || token.generation == currentShellGeneration),
   373	                generation: currentShellGeneration,
   374	                replayLeg: currentReplayLeg,
   375	                arbitrationEpoch: currentArbitrationEpoch
   376	            )
   377	        }
   378	        guard initial.eligible, token.isCurrent() else { return false }
   379	        return try lock.airttySync {
   380	            guard inputState == .active, !_isClosed, currentControl.canWrite,
   381	                  token.handleID == clientInstanceID,
   382	                  currentReplayLeg == initial.replayLeg,
   383	                  currentShellGeneration == initial.generation,
   384	                  currentArbitrationEpoch == initial.arbitrationEpoch else { return false }
   385	            _resizedSizes.append(size)
   386	            if let error = airttyPopFirst(&resizeErrors) { throw error }
   387	            return true
   388	        }
   389	    }
   390	
   391	    func detachForTermination() async { _ = detach(preservePending: false) }
Terminal/TerminalSessionAdmissionTypes.swift:4:struct WriteAdmissionStamp: Sendable, Equatable {
Terminal/TerminalSessionAdmissionTypes.swift:71:struct WriteAdmissionSnapshot: Sendable, Equatable {

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cd Packages/SSHMonKit/Sources/SSHMonCore; nl -ba Connection/AirTTYClientPTY.swift | sed -n '335,365p'; cat -n Terminal/TerminalSessionAdmissionTypes.swift | head -133; rg -n 'resize|arbitrationEpoch' Connection/*Activity*; cd ../../../..; sed -n '187,231p;291,324p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift; sed -n '204,259p;367,383p' Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
   335	        }
   336	        try await activity.sendControl(AirTTYPTYFrame.resize, AirTTYConnectionJSON.makeEncoder().encode(size))
   337	    }
   338	
   339	    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   340	        try await activity.resize(size, token: token)
   341	    }
   342	
   343	    func waitExit() async throws -> Int32? { try await outputTask.value }
   344	
   345	    var latestControlState: AirTTYPTYControlState { get async { await activity.controlState } }
   346	
   347	    func hasAcceptedHostCloseVerdict(for requestID: String) async -> Bool {
   348	        await activity.hasAcceptedHostCloseVerdict(for: requestID)
   349	    }
   350	
   351	    func requestHostClose() async -> AirTTYHostCloseSendResult {
   352	        let requestID: String
   353	        switch await activity.beginHostClose() {
   354	        case .stopped: return .stopped
   355	        case .alreadyPending(let existing): return .alreadyPending(requestID: existing)
   356	        case .send(let generated): requestID = generated
   357	        }
   358	        let payload: Data
   359	        do { payload = try AirTTYPTYCloseTracker.encodeClosePayload(requestID: requestID) }
   360	        catch {
   361	            await activity.clearPendingHostCloseOnSendFailure()
   362	            return .failed(AirTTYConnectionHTTP.protocolError("Failed to encode PTY close request"))
   363	        }
   364	        let result = await withTaskGroup(of: AirTTYHostCloseSendResult.self) { group in
   365	            group.addTask { [activity] in
     1	import Foundation
     2	
     3	/// Identity installed with the displayed frame. Permission itself belongs to delivered.
     4	struct WriteAdmissionStamp: Sendable, Equatable {
     5	    var handleID: String?
     6	    var attachEpoch: UInt64 = 0
     7	    var sessionID: String?
     8	    var writableGeneration: UInt64?
     9	    var generationEpoch: UInt64 = 0
    10	    var permissionEpoch: UInt64 = 0
    11	    var online = false
    12	    var inReplay = false
    13	    var connectionEpoch: UInt64 = 0
    14	    /// Connection-minted replay leg carried verbatim from `.attached` (0) and `.replayLegChanged`.
    15	    var replayLeg: UInt64 = 0
    16	
    17	    var attachmentStamp: AttachmentIdentityStamp? {
    18	        guard online, let sessionID, let generation = writableGeneration else { return nil }
    19	        return AttachmentIdentityStamp(
    20	            attachEpoch: attachEpoch,
    21	            handleID: handleID,
    22	            sessionID: sessionID,
    23	            generation: generation,
    24	            generationEpoch: generationEpoch
    25	        )
    26	    }
    27	}
    28	
    29	struct AttachmentIdentityStamp: Sendable, Equatable {
    30	    let attachEpoch: UInt64
    31	    let handleID: String?
    32	    let sessionID: String
    33	    let generation: UInt64
    34	    let generationEpoch: UInt64
    35	}
    36	
    37	struct TerminalControlTarget: Sendable, Equatable {
    38	    let sessionID: String
    39	    let generation: UInt64
    40	    let attachEpoch: UInt64
    41	    let generationEpoch: UInt64
    42	    let connectionEpoch: UInt64
    43	    let replayLeg: UInt64
    44	}
    45	
    46	struct TerminalControlAdmission: Sendable, Equatable {
    47	    let target: TerminalControlTarget
    48	    let role: AirTTYPTYControlState.Role
    49	    let arbitrationEpoch: UInt64
    50	}
    51	
    52	struct WriteAdmission: Sendable, Equatable {
    53	    enum Kind: Sendable, Equatable {
    54	        case user, reply(generation: UInt64?), delivery, resize
    55	    }
    56	
    57	    let kind: Kind
    58	    let stamp: WriteAdmissionStamp
    59	
    60	    var sessionID: String? { stamp.sessionID }
    61	    var generation: UInt64? { stamp.writableGeneration }
    62	    var attachmentStamp: AttachmentIdentityStamp? { stamp.attachmentStamp }
    63	    var immediateSessionID: String? {
    64	        switch kind {
    65	        case .reply, .delivery: sessionID
    66	        case .user, .resize: nil
    67	        }
    68	    }
    69	}
    70	
    71	struct WriteAdmissionSnapshot: Sendable, Equatable {
    72	    let isOpen: Bool
    73	    let current: WriteAdmissionStamp
    74	    let writable: Bool
    75	
    76	    var permitsUnboundReservation: Bool { isOpen && current.attachEpoch == 0 }
    77	
    78	    func capture(_ kind: WriteAdmission.Kind, from stamp: WriteAdmissionStamp) -> WriteAdmission? {
    79	        let admission = WriteAdmission(kind: kind, stamp: stamp)
    80	        return validate(admission) == nil ? admission : nil
    81	    }
    82	
    83	    var currentAttachmentStamp: AttachmentIdentityStamp? { current.attachmentStamp }
    84	
    85	    func captureAttachmentIdentity(from stamp: WriteAdmissionStamp) -> AttachmentIdentityStamp? {
    86	        guard let candidate = stamp.attachmentStamp, matchesAttachmentIdentity(candidate) else { return nil }
    87	        return candidate
    88	    }
    89	
    90	    func matchesAttachmentIdentity(_ identity: AttachmentIdentityStamp) -> Bool {
    91	        guard isOpen, let current = current.attachmentStamp else { return false }
    92	        return current == identity
    93	    }
    94	
    95	    /// A nil rejection means valid. Only Connection decides how to queue offline input.
    96	    func validate(_ admission: WriteAdmission) -> TerminalDeliveryRejection? {
    97	        guard isOpen else { return .closed }
    98	        let stamp = admission.stamp
    99	        guard stamp.attachEpoch == current.attachEpoch, stamp.handleID == current.handleID,
   100	              current.sessionID != nil, stamp.sessionID == current.sessionID else { return .notAttached }
   101	        switch admission.kind {
   102	        case .user:
   103	            break
   104	        case .reply, .delivery:
   105	            guard stamp.online, current.online,
   106	                  stamp.connectionEpoch == current.connectionEpoch else { return .notAttached }
   107	        case .resize:
   108	            guard !stamp.inReplay, !current.inReplay, stamp.online, current.online,
   109	                  stamp.connectionEpoch == current.connectionEpoch,
   110	                  stamp.replayLeg == current.replayLeg else { return .notAttached }
   111	        }
   112	        guard stamp.generationEpoch == current.generationEpoch,
   113	              stamp.writableGeneration == current.writableGeneration,
   114	              let generation = current.writableGeneration else { return .staleGeneration }
   115	        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
   116	        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
   117	        return nil
   118	    }
   119	}
   120	
   121	struct ResizeAdmissionState: Sendable, Equatable {
   122	    let isTerminated: Bool
   123	    let isHistoryOnly: Bool
   124	    let parsed: WriteAdmissionStamp
   125	    let parsedRole: AirTTYPTYControlState.Role?
   126	    let deliveredAttachEpoch: UInt64
   127	    let deliveredWritable: Bool
   128	    let deliveredRole: AirTTYPTYControlState.Role?
   129	    let deliveredPermissionEpoch: UInt64
   130	    let latestLocalLayoutSize: TerminalSize
   131	    let localLayoutRevision: UInt64
   132	    let lastSubmittedResizeRevision: UInt64
   133	    let deliveredSnapshot: WriteAdmissionSnapshot
Connection/AirTTYPTYActivity.swift:435:                            replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch) else { return false }
Connection/AirTTYPTYActivity.swift:457:        isHandoff: Bool = false, claim: AirTTYControlClaim? = nil, resizeAuth: ResizeAuth? = nil
Connection/AirTTYPTYActivity.swift:466:                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)
Connection/AirTTYPTYActivity.swift:469:            if let resizeAuth {
Connection/AirTTYPTYActivity.swift:470:                guard canSendResize(resizeAuth) else { return SendOutcome.permissionRevoked }
    func testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks() async throws {
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        // 1. Same-handle `.reconnecting` -> offline resize -> `.reconnected` as shared observer (R3 P1 #1): ZERO resize!
        let sameHandleTransport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-sh-same")),
            .controlChanged(sharedObserver),
            .replayEnded(at: 0)
        ])
        let sameCore = makeCore(transport: sameHandleTransport, initialSize: TerminalSize(cols: 80, rows: 24))
        sameCore.start()
        try await waitForState("same-handle shared observer online") { sameCore.state.controlState == sharedObserver && sameCore.state.canWrite }
        await sameHandleTransport.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
        try await waitForState("same-handle reconnecting") { sameCore.state.link == .reconnecting(attempt: 1, retryIn: 1.0) }
        sameCore.resize(TerminalSize(cols: 120, rows: 40))
        await sameHandleTransport.inject(.reconnected)
        try await waitForState("same-handle reconnected") { if case .attached = sameCore.state.link { return true }; return false }
        await sameCore.waitUntilParserIdle(); await sameCore.driver.writer.drain()
        let afterSameReconnect = (await sameHandleTransport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertTrue(afterSameReconnect.isEmpty, "Same-handle shared observer reconnect must NOT submit offline layout revision")
        await sameCore.detach()

        // 2. Replacement-handle reconnect as shared observer (R2 P1 #1) + subsequent live shared-writer resize!
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-sh1")), .controlChanged(Self.controller),
            .replayEnded(at: 0), .daemonRestarting
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        try await waitForState("entered daemonRestarting") { core.state.link == .daemonRestarting }
        core.resize(TerminalSize(cols: 120, rows: 40))
        await transport.inject(.attached(makeAttachedInfo(sessionID: "s-sh2")))
        await transport.inject(.controlChanged(sharedObserver))
        await transport.inject(.replayEnded(at: 0))
        try await waitForState("reconnected as shared observer") { core.state.controlState == sharedObserver }
        await core.waitUntilParserIdle(); await core.driver.writer.drain()
        let afterReconnect = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertTrue(afterReconnect.isEmpty, "Replacement shared observer reconnect must NOT auto-submit offline revision")
        core.resize(TerminalSize(cols: 130, rows: 42))
        await core.driver.writer.drain()
        let afterLive = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(afterLive, [TerminalSize(cols: 130, rows: 42)])
        await core.detach()
    }

    func testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance() async throws {
        // 4. Replay-blocked promotion -> demotion back to shared observer with unchanged submitted revision MUST NOT emit
        // a stale forced resize once replay ends (R3 P1 #2)!
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        await fake.inject(.controlChanged(sharedObserver))
        try await waitForState("demoted to shared observer") { core.state.controlState == sharedObserver }
        await fake.inject(.replayLegChanged(leg: 2, inReplay: true))
        await fake.inject(.controlChanged(Self.controller))
        await fake.inject(.controlChanged(sharedObserver))
        await fake.inject(.replayEnded(at: 0))
        await core.waitUntilParserIdle(); await core.driver.writer.drain()
        XCTAssertEqual(transport.attempts.withLock { $0.count }, 3, "Demotion to shared observer during replay must retire forced promotion obligation")
        await core.detach()
    }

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
            // Independently computed geometry at ALL 4 backing scales with active scaling AND 2D panning:
            // viewport 20x8 (160x128pt), frame 60x20 (480x320pt) -> minScale = 0.5 (240x160pt, maxPan = 80x32pt),
            // requested panOffset = (8pt, 4pt) (unclamped!), clipX = 0..<80pt.
            for (scaleIdx, backingScale) in [1.0, 1.5, 2.0, 3.0].enumerated() {
                var presentation = TerminalRenderFixtureBuilder.makePresentation(
                    cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
                )
                presentation.transform.minViewportScale = 0.5
                presentation.transform.panOffset = TerminalPoint(x: 8.0, y: 4.0)
                presentation.transform.clipRect = TerminalRect(x: 0, y: 0, width: 80, height: 128)
                let s = backingScale
                let scissorRightPx = Int(ceil(80.0 * s))
                let blank = String(repeating: " ", count: 60)

                // Row 1 (normal): 4 solid blocks at cols 6..<10 -> xPt=[16..32], yPt=[4..12]; scissor probe at cols 20..<35 (xPt=[72..132]).
                // Row 2 & Row 4: blank spacer rows (must have 0 drawn pixels -> proves zero vertical bleed!).
                // Row 3 (DECDWL): 4 solid blocks at cols 6..<10 -> xPt=[40..72] (2x width=32pt!), yPt=[20..28].
                // Row 5 (DECDHL-top) & Row 6 (DECDHL-bottom): 4 solid blocks at cols 4..<8 -> xPt=[24..56], yPt=[36..52] (2x height=16pt!).
                let row1Text = String(repeating: " ", count: 6) + "████" + String(repeating: " ", count: 10) + String(repeating: "█", count: 15) + String(repeating: " ", count: 25)
                let row3Text = String(repeating: " ", count: 6) + "████" + String(repeating: " ", count: 50)
                let row5Text = String(repeating: " ", count: 4) + "████" + String(repeating: " ", count: 52)
                let decLines = [blank, row1Text, blank, row3Text, blank, row5Text, row5Text] + Array(repeating: blank, count: 13)
                var decFrame = TerminalRenderFixtureBuilder.makeFrame(
                    lines: decLines, cols: 60, rows: 20, cursor: TerminalFrameCursor(col: 0, row: 19)
    private static func assertPixelBox(
        _ box: PixelBox,
        expectedMinX: Double,
        expectedMaxX: Double,
        expectedMinY: Double,
        expectedMaxY: Double,
        tolerance: Double,
        label: String
    ) {
        XCTAssertEqual(Double(box.minX), expectedMinX, accuracy: tolerance, "\(label) minX mismatch")
        XCTAssertEqual(Double(box.maxX), expectedMaxX, accuracy: tolerance, "\(label) maxX mismatch")
        XCTAssertEqual(Double(box.minY), expectedMinY, accuracy: tolerance, "\(label) minY mismatch")
        XCTAssertEqual(Double(box.maxY), expectedMaxY, accuracy: tolerance, "\(label) maxY mismatch")
    }

    // MARK: - 6. clearSessionScopedState Resets Pan & Manual Scale


hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "nl -ba Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift | sed -n '135,185p'; sed -n '12,29p;45,52p' /tmp/airtty-term-size-bc-final-specs.md; sed -n '49,83p' docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md; head -3 docs/refactor/dispatch/TERM-size-B-review-{codex,r2-codex}.last.md; cat docs/refactor/cards/TERM-size-contract.md | tail -13; rg -n 'resize|仲裁' docs/refactor/cards/AGY-CODE-RULES.md; /Applications/Xcode.app/Contents/Developer/usr/bin/git diff HEAD -- Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
   135	}
   136	
   137	extension AirTTYPTYActivity {
   138	    func canSendResize(_ auth: ResizeAuth) -> Bool {
   139	        guard !Task.isCancelled, !stopped, !deliveryGate.isCancelled, canWrite,
   140	              auth.revocationSeq == permissionRevocationSeq,
   141	              auth.token.replayLeg == splitter.replayLeg,
   142	              auth.token.handleID == deliveryGate.clientInstanceID,
   143	              auth.token.isCurrent() else { return false }
   144	        if let expectedGen = auth.token.generation {
   145	            guard expectedGen == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return false }
   146	        }
   147	        return true
   148	    }
   149	
   150	    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   151	        guard size.cols >= 2, size.rows >= 1,
   152	              UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
   153	            throw AirTTYConnError(code: .invalidRequest, message: "PTY dimensions must be >= 2x1 and fit in 16 bits")
   154	        }
   155	        let auth = ResizeAuth(revocationSeq: permissionRevocationSeq, token: token)
   156	        guard canSendResize(auth) else { return false }
   157	        let payload = try AirTTYConnectionJSON.makeEncoder().encode(size)
   158	        let bytes = AirTTYStreamFrame.encode(AirTTYPTYFrame.resize, payload)
   159	        return try await send(bytes, frameType: AirTTYPTYFrame.resize, payload: payload, resizeAuth: auth) == .sent
   160	    }
   161	
   162	    static func writeDeniedReason(for control: AirTTYPTYControlState) -> String {
   163	        control.controllerDeviceName != nil
   164	            ? "session write control is held by another attachment"
   165	            : "attachment is in observer mode; send claim_control to write"
   166	    }
   167	
   168	    static func permissionDeniedError(_ reason: String) -> AirTTYConnError {
   169	        AirTTYConnError(code: .policyDenied, message: reason, retryable: false, stage: .channel, reason: .notPermitted)
   170	    }
   171	}
## 一、四项核心所有权不变量（零影子状态）

1. **网格唯一所有权**：远程/托管会话（`!isHistoryOnly`）的 SwiftTerm 网格（`stateGuard`、`TerminalRenderFrame.cols/rows`、`TerminalLayoutSnapshot.columns/rows`、`TerminalSessionState.gridSize`、checkpoint）唯一由宿主有序流 `.outputSize(cols:rows:atOffset:)` 驱动（冷恢复收到首条 `.outputSize` 前沿用存档尺寸）；`.historyOnly` 离线档案仍允许本地重排。`presence_update` 中的 `cols/rows` 仅供列表展示，严禁改网格。托管会话禁用 DECCOLM（`\e[?3h`/`\e[?3l`）单方面改列数。
2. **本地布局意图唯一所有权**：`TerminalSessionInputGate.State` 独占唯一的 `(latestLocalLayoutSize: TerminalSize, localLayoutRevision: UInt64, lastSubmittedResizeRevision: UInt64)`。`PendingFull` 不保存 `localLayoutChanged`，`TerminalSessionTransportWriter` 不缓存独立 `size` 副本。无论 `core.resize(_:)` 还是有效非 superseded `submitConfiguration(_:)` 均在 `inputGate.lock` 内原子更新 `(latestLocalLayoutSize, localLayoutRevision)` 并唤醒 `writer.notifyLocalLayoutChanged()`；`writer` 在 `resolve()` 时实时读取 `InputGate` 最新 `(size, rev)`；仅 `transport.resize` 实际写线返回 `true` 时推进 `lastSubmittedResizeRevision`。
3. **Connection 单点铸造请求身份（`replayLeg` + `arbitrationEpoch` 对称模型，零 `pendingClaim`）**：
   - `AirTTYPTYFrameSplitter` 独占 `private(set) var replayLeg: UInt64 = 0`（每次 `applyReplayBoundary` 自增 `+1`）与 `private(set) var arbitrationEpoch: UInt64 = 1`（`init` 初始为 `1` 并盖在 `initialControl` 上；每次实际角色变化自增 `+1` 并盖在发出的 `.controlChanged(state)` 上）；`AirTTYPTYActivity` 直接读 `splitter.replayLeg` 与 `splitter.arbitrationEpoch`。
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
   - `applyOverflowReset`：清除 `atOffset <= baseOffset` 的旧边界并强制置 `currentOutputSize = nil`。
   - `applyReplayBoundary`：`replayLeg &+= 1`，清空 `pendingSizes`/`pendingSizeIndex`/`currentOutputSize = nil`，角色若变则 `arbitrationEpoch &+= 1`；设 `hasReplay = message.currentOffset > offset`；依次发射 `[.replayLegChanged(leg: replayLeg, inReplay: hasReplay), .controlChanged(stampedControl)]`，当 `!hasReplay` 追加 `.replayEnded(at: offset)`。
   - `splitData`：在处理 `recoveryBytes > 0` 与真实字节**之前**先 drain `atOffset == offset` 的 `pendingSizes` 并强制 `guard currentOutputSize != nil else { throw protocolError }`；按 `min(nextSizeOffset, nextGenerationOffset, replayUntil, chunkEnd)` 切分，块尾同步推进恰等于新 `offset` 的边界；零输出 `exit` 不要求先有 `outputSize`。
7. `AirTTYPTYActivity.swift` — `handleControl(.outputSize)` 转发 splitter；`resize(_:token:) async throws -> Bool` 在入口及写线前双重比对 `token.replayLeg == splitter.replayLeg` + `canWrite` + `revocationSeq` + `token.isCurrent()` + 代次；`claimControl(_:size:)` 在入口及写线前双重比对 `claim.matches(..., replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)`；保留 P1 直连 `PTYHandle.resize(_:)`。
8. `AirTTYPTYHandshake.swift` — 新增 `func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool`。
9. `AirTTYClientPTY.swift` — 转发 `resize(_:token:) -> Bool` 至 `activity.resize(_:token:)`。
10. `AirTTYTerminalAttachment.swift` — 实现 `public func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool`（验权失败立即返回 `false` 不改 `self.size`；仅 `sent == true && handle?.clientInstanceID == target.clientInstanceID && token.isCurrent()` 更新 `self.size`）；删除 `:175-177` 附着后无条件 `opened.resize(size)`；`recordDelivered` 显式 `break` 新事件。
11. `AirTTYTerminalAttachment+Input.swift` — `AirTTYControlClaim` 携带 `replayLeg`、`arbitrationEpoch`、`isCurrent`；`claimControl(forSessionID:expectedGeneration:expectedReplayLeg:expectedArbitrationEpoch:size:isCurrent:)` 复用校验三元组 + `pendingClaim.request.isCurrent()`。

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
==> docs/refactor/dispatch/TERM-size-B-review-codex.last.md <==
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 7 | P2: 7


==> docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md <==
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 4 | P2: 5

- App 端网格尺寸 = 收到的最近一次权威尺寸，所有角色一致。本地窗口尺寸只作为「意图」在可写时上送。

## 线上格式（PTY 流控制帧，JSON，与 `outputGeneration` 同一机制）
```json
{"type":"outputSize","cols":94,"rows":37,"atOffset":8693}
```
- `atOffset`：从该输出偏移起（含）字节按此尺寸解析。
- 每个附着在**第一个数据字节之前**收到一次，值为其起始游标处生效的尺寸（回放从旧偏移开始时给旧尺寸）。
- 之后每次权威尺寸变化，在提交时刻的输出偏移处插入，**即使没有新输出也立即宣告**；尺寸未变不发。同一偏移多次变化只保留最后一个（中间没有字节需要按它解析）。
- 宿主按偏移记录尺寸边界（与 shell 代次边界同一结构，随环形缓冲淘汰）；溢出重置时，重置点生效的尺寸排在恢复字节之前。冷恢复从存档偏移续接时，宿主宣告该偏移处生效的尺寸。
- shell 替换不重置尺寸。
- `presence_update` 中的 `cols/rows` 降为「信息」（列表显示用），客户端不得据此改网格。
- 严格解码：`cols` ≥ 2（SwiftTerm 下限）、`rows` ≥ 1，`atOffset` 必填；缺失即协议错误。netd 在控制协议能力中声明 `outputSize`，客户端校验。项目无已发布用户，不做版本兼容。
diff --git a/Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift b/Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
index 8cd6f7f4..20a990b4 100644
--- a/Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
+++ b/Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
@@ -4562,7 +4562,9 @@ open class Terminal {
             case 3:
                 if allow80To132 {
                     // DECCOLM
-                    resize (cols: 80, rows: rows)
+                    if options.allowRemoteDECCOLMResize {
+                        resize (cols: 80, rows: rows)
+                    }
                     resetToInitialState()
                 }
             case 4: // DECSCLM - Jump scroll mode
@@ -4790,7 +4792,9 @@ open class Terminal {
                 
             case 3: // DECCOLM - go to 132 col mode
                 if allow80To132 {
-                    resize (cols: 132, rows: rows)
+                    if options.allowRemoteDECCOLMResize {
+                        resize (cols: 132, rows: rows)
+                    }
                     resetToInitialState()
                 }
             case 4: // Smooth scroll mode

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "rg -n -C3 'permissionRevocationSeq (\\&|\\+|=)' Packages/SSHMonKit/Sources/SSHMonCore/Connection; sed -n '361,409p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift; g=/Applications/Xcode.app/Contents/Developer/usr/bin/git; "'$g status --porcelain -uall | shasum; $g ls-files --others -- mesh/{proto,ptyhost,connsvc}/ mesh/conn/wire_pty.go '"'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json' | wc -l; nl -ba Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift | sed -n '457,479p'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-68-        self.deliveryGate = AirTTYPTYDeliveryGate(clientInstanceID: clientInstanceID)
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-69-        self.canResume = session.ptySessionId != nil
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-70-        self.splitter = try AirTTYPTYFrameSplitter(session: session)
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift:71:        self.permissionRevocationSeq = session.control.canWrite ? 0 : 1
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-72-        self.writableShellGeneration = session.shellGeneration; self.ackedShellGeneration = session.shellGeneration
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-73-        self.feedback = feedback; self.readHooks = readHooks; self.writeFailureGrace = writeFailureGrace
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-74-    }
--
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-134-        sessionChanged(await events.observation(sessionID))
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-135-        if inputState == .closed { return .discarded(bytes: data.count) }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-136-        guard generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration,
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift:137:              canWrite, permissionRevocationSeq == revocationSeq else {
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-138-            return .discarded(bytes: data.count)
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-139-        }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-140-        if handoffState.isUnreleased {
--
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-210-    }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-211-
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-212-    func canAdoptInitialInput(generation: UInt64) -> Bool {
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift:213:        !stopped && permissionRevocationSeq == 0 && canWrite && writableShellGeneration == generation && ackedShellGeneration == generation
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-214-    }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-215-
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-216-    func relinquish(resuming generation: UInt64?, finishImmediately: Bool = false) -> Data? {
--
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-352-    }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-353-    private func reconcileControlState(wasWritable: Bool) {
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-354-        guard !canWrite else { return }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift:355:        if wasWritable { permissionRevocationSeq &+= 1 }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-356-        discardAllUnsentInput(releaseHandoff: false)
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-357-    }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift-358-    private func beginShellGenerationFreeze(_ newGeneration: UInt64) {
    func testFakePTYHandleResizeRejectsArbitrationEpochABAAndAwaitingReplacement() async throws {
        let controller = AirTTYPTYControlState(role: .controller, writeMode: "shared", controllerDeviceName: "MyMac")
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let handle = FakePTYHandle(
            sessionID: "s-fake-id",
            ptySessionID: "pty-fake-id",
            shellGeneration: 1,
            control: controller,
            route: route
        )
        let handleID = handle.clientInstanceID
        let validToken = TerminalWriteToken(
            handleID: handleID, generation: 1, replayLeg: 0, isCurrent: { true }
        )
        let ok = try await handle.resize(TerminalSize(cols: 90, rows: 30), token: validToken)
        XCTAssertTrue(ok)
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])

        // 1. Arbitration-epoch ABA (`controller -> shared observer -> controller`) during off-lock `token.isCurrent()` MUST reject!
        let abaToken = TerminalWriteToken(handleID: handleID, generation: 1, replayLeg: 0) {
            handle.emitEvent(.controlChanged(sharedObserver))
            handle.emitEvent(.controlChanged(controller))
            return true
        }
        let abaAccepted = try await handle.resize(TerminalSize(cols: 110, rows: 35), token: abaToken)
        XCTAssertFalse(abaAccepted, "Arbitration epoch ABA during token.isCurrent() must reject stale FakePTYHandle.resize")
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])

        // 2. `.awaitingReplacement` via `interruptTransport(daemonUnavailable)` MUST reject FakePTYHandle.resize!
        handle.interruptTransport(AirTTYConnError(code: .daemonUnavailable, message: "daemon restarted", retryable: true, stage: .channel))
        let afterInterrupt = try await handle.resize(TerminalSize(cols: 120, rows: 40), token: validToken)
        XCTAssertFalse(afterInterrupt, ".awaitingReplacement handle must reject FakePTYHandle.resize")
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])
    }
}
fd2063808435facfada7a10018acbea34170e1f4  -
       0
   457	        isHandoff: Bool = false, claim: AirTTYControlClaim? = nil, resizeAuth: ResizeAuth? = nil
   458	    ) async throws -> SendOutcome {
   459	        let previous = writeTail; writeID &+= 1; let id = writeID; let onBeforeWrite = readHooks?.onBeforeWireWrite
   460	        let task = Task { [wire] in
   461	            _ = try await previous?.value; try Task.checkCancellation()
   462	            if let onBeforeWrite { await onBeforeWrite(frameType, payload) }
   463	            if let claim {
   464	                guard !stopped, !deliveryGate.isCancelled,
   465	                      claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
   466	                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)
   467	                else { return SendOutcome.discarded }
   468	            }
   469	            if let resizeAuth {
   470	                guard canSendResize(resizeAuth) else { return SendOutcome.permissionRevoked }
   471	            }
   472	            if let generation {
   473	                guard !Task.isCancelled, inputState == .open, !handoffState.isUnreleased else { return SendOutcome.discarded }
   474	                guard generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return SendOutcome.staleGeneration }
   475	                guard canWrite, revocationSeq.map({ $0 == permissionRevocationSeq }) ?? true else { return SendOutcome.permissionRevoked }
   476	            }
   477	            try await wire.write(bytes)
   478	            if isHandoff, !handoffState.chunks.isEmpty { handoffState.retireFirst(flushed: true) }
   479	            return SendOutcome.sent

hook: PostToolUse
hook: PostToolUse Completed
codex
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 1 | P2: 0

## Round 3 re-verification

| Finding | Result | Assessment |
|---|---|---|
| P1 #1 — Shared observer reconnect | **PASS** | `LiveConnectionTarget` requires matching online connection epochs. Both reconnect variants have regression coverage. |
| P1 #2 — Forced promotion surviving demotion | **PARTIAL** | Queued obligations are correctly pruned. An already admitted forced resize can still survive demotion before wire submission. |
| P2 #1 — FakePTYHandle identity | **PASS** | Active-state and arbitration-epoch revalidation are present, with ABA and awaiting-replacement tests. |
| P2 #2 — GPU pixel-box assertions | **PASS** | Four-scale, actively panned Metal assertions use independently calculated bounds with ≤1 px tolerance. |
| P2 #3 — Swift file limits | **PASS** | All 116 non-upstream modified/new Swift files satisfy the 500-line ceiling. |

## Remaining P1

### Forced controller synchronization loses its ownership requirement after admission

**Locations** under `Packages/SSHMonKit/Sources/SSHMonCore/`

- `Terminal/TerminalSessionTransportWriter.swift:163–185,245–264,407–412`
- `Terminal/TerminalSessionInputGate.swift:32–41,308–315`
- `Terminal/TerminalSessionAdmissionTypes.swift:107–117`
- `Connection/AirTTYTerminalAttachment+Input.swift:138–159`
- `Connection/AirTTYPTYActivity.swift:353–355,459–477`

The new obligation correctly owns queued forced synchronization. However, `nextResize()` converts it into an ordinary writable resize admission. The obligation ID participates in completion bookkeeping but does not constrain the transport token.

**Concrete counterexample**

1. A shared observer has already submitted its local layout revision.
2. Promotion to controller creates a forced synchronization.
3. The writer dequeues the request. Pause execution at `onBeforeWireWrite`.
4. The attachment becomes a shared observer again, remaining writable. Both `permissionEpoch` and `permissionRevocationSeq` remain unchanged.
5. Core processes the demotion and prunes `controllerObligation`.
6. Release the paused write. `canSendResize()` accepts the ordinary resize token because its generation, replay leg, writability and permission identity remain valid.
7. The stale forced resize reaches the host and can overwrite the new controller’s dimensions.

The added regression at `TerminalAuthoritativeSizeTests.swift:291–302` covers demotion **before dequeue**, leaving this in-flight case uncovered.

**Structural fix**

Preserve submission provenance through final wire admission. Controller-derived synchronization should carry its originating controller arbitration identity and require that identity to remain current through wire submission. Explicit live shared-writer resizes should retain their existing writable semantics.

Use the existing Connection-minted arbitration epoch. Add a deterministic `onBeforeWireWrite` regression demonstrating zero resize bytes, unchanged attachment size and unchanged submitted revision after shared-mode demotion. Include controller → shared observer → controller ABA coverage.

## Boundary and integrity verification

| Check | Result |
|---|---|
| Protected TERM-size-A tracked changes | **0** — `git diff HEAD --exit-code` returned 0 |
| Protected TERM-size-A untracked files, including ignored inventory | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files exceeding 500 lines | **0** |
| Upstream `Terminal.swift` | 7,519 lines, exclusively the two required DECCOLM guards |
| Files modified during review | **0** — initial and final Git status fingerprints match |

This was a read-only source and regression-test inspection. I did not execute builds, tests or Metal captures.

**Final disposition:** Four Round 3 findings are closed. P1 #2 remains open at the in-flight transport boundary.
hook: Stop
hook: Stop Completed
tokens used
49,675
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 1 | P2: 0

## Round 3 re-verification

| Finding | Result | Assessment |
|---|---|---|
| P1 #1 — Shared observer reconnect | **PASS** | `LiveConnectionTarget` requires matching online connection epochs. Both reconnect variants have regression coverage. |
| P1 #2 — Forced promotion surviving demotion | **PARTIAL** | Queued obligations are correctly pruned. An already admitted forced resize can still survive demotion before wire submission. |
| P2 #1 — FakePTYHandle identity | **PASS** | Active-state and arbitration-epoch revalidation are present, with ABA and awaiting-replacement tests. |
| P2 #2 — GPU pixel-box assertions | **PASS** | Four-scale, actively panned Metal assertions use independently calculated bounds with ≤1 px tolerance. |
| P2 #3 — Swift file limits | **PASS** | All 116 non-upstream modified/new Swift files satisfy the 500-line ceiling. |

## Remaining P1

### Forced controller synchronization loses its ownership requirement after admission

**Locations** under `Packages/SSHMonKit/Sources/SSHMonCore/`

- `Terminal/TerminalSessionTransportWriter.swift:163–185,245–264,407–412`
- `Terminal/TerminalSessionInputGate.swift:32–41,308–315`
- `Terminal/TerminalSessionAdmissionTypes.swift:107–117`
- `Connection/AirTTYTerminalAttachment+Input.swift:138–159`
- `Connection/AirTTYPTYActivity.swift:353–355,459–477`

The new obligation correctly owns queued forced synchronization. However, `nextResize()` converts it into an ordinary writable resize admission. The obligation ID participates in completion bookkeeping but does not constrain the transport token.

**Concrete counterexample**

1. A shared observer has already submitted its local layout revision.
2. Promotion to controller creates a forced synchronization.
3. The writer dequeues the request. Pause execution at `onBeforeWireWrite`.
4. The attachment becomes a shared observer again, remaining writable. Both `permissionEpoch` and `permissionRevocationSeq` remain unchanged.
5. Core processes the demotion and prunes `controllerObligation`.
6. Release the paused write. `canSendResize()` accepts the ordinary resize token because its generation, replay leg, writability and permission identity remain valid.
7. The stale forced resize reaches the host and can overwrite the new controller’s dimensions.

The added regression at `TerminalAuthoritativeSizeTests.swift:291–302` covers demotion **before dequeue**, leaving this in-flight case uncovered.

**Structural fix**

Preserve submission provenance through final wire admission. Controller-derived synchronization should carry its originating controller arbitration identity and require that identity to remain current through wire submission. Explicit live shared-writer resizes should retain their existing writable semantics.

Use the existing Connection-minted arbitration epoch. Add a deterministic `onBeforeWireWrite` regression demonstrating zero resize bytes, unchanged attachment size and unchanged submitted revision after shared-mode demotion. Include controller → shared observer → controller ABA coverage.

## Boundary and integrity verification

| Check | Result |
|---|---|
| Protected TERM-size-A tracked changes | **0** — `git diff HEAD --exit-code` returned 0 |
| Protected TERM-size-A untracked files, including ignored inventory | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files exceeding 500 lines | **0** |
| Upstream `Terminal.swift` | 7,519 lines, exclusively the two required DECCOLM guards |
| Files modified during review | **0** — initial and final Git status fingerprints match |

This was a read-only source and regression-test inspection. I did not execute builds, tests or Metal captures.

**Final disposition:** Four Round 3 findings are closed. P1 #2 remains open at the in-flight transport boundary.
