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
session id: 01a2ada0-e6d6-7692-af03-c2e216a6cc82
--------
user
You are conducting **Round 5 (final sign-off) read-only adversarial code review** of **TERM-size-B** in the current working directory (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7`).

Do NOT modify any files. Read-only inspection only.

## Prior Convergence
- Round 4 (`docs/refactor/dispatch/TERM-size-B-review-r4-codex.last.md`): `P0: 0 | P1: 1 | P2: 0`.
- All 4 other Round 3 findings were PASS; all P2s were 0; all 116 non-upstream modified/new Swift files were `<= 500` lines; 0 protected `TERM-size-A` files touched.

## Sole Remaining Round 4 P1 — Structural Fix Applied
**R4 P1: Forced controller synchronization loses its ownership requirement after admission**
- Added `requiredControllerArbitrationEpoch: UInt64?` (default `nil`) to `TerminalWriteToken` (`TerminalPTYTransport.swift`) and `case resize(controllerArbitrationEpoch: UInt64?)` to `WriteAdmission.Kind` (`TerminalSessionAdmissionTypes.swift`).
- Added `role` and `arbitrationEpoch` to `WriteAdmissionSnapshot` (`TerminalSessionAdmissionTypes.swift`, `TerminalSessionInputGate.swift`) so `WriteAdmissionSnapshot.validate` (used by `token.isCurrent()`) immediately rejects controller-derived resizes the instant `delivered.role != .controller || delivered.arbitrationEpoch != requiredControllerEpoch`.
- `TerminalSessionTransportWriter.swift`:
  - Bound `ControllerTarget` to `arbitrationEpoch` (`parsedArbitrationEpoch > 0 && parsedArbitrationEpoch == deliveredArbitrationEpoch`) and `FailedResizeAttempt` to `requiredControllerArbitrationEpoch`.
  - In `resolve(using:)`, all controller resizes (`isController == true`, covering forced promotion sync, automatic controller reconciliation, and live controller resizes) stamp `controllerArbitrationEpoch = admissionState.parsedArbitrationEpoch`, whereas explicit live shared-writer resizes (`!isController`) keep `controllerArbitrationEpoch = nil` (ordinary writable semantics).
- `TerminalSessionInputGate.token(for:)` propagates `requiredControllerArbitrationEpoch` onto `TerminalWriteToken`, and `TerminalSessionInputGate.update` triggers `onAdmissionChanged` on `parsed.arbitrationEpoch` changes as well.
- `AirTTYPTYActivity.canSendResize(_:)` (`AirTTYTerminalAttachment+Input.swift`) enforces `splitter.controlState.role == .controller && splitter.arbitrationEpoch == requiredEpoch` at final wire submission (inside `AirTTYPTYActivity.send` AFTER `onBeforeWireWrite`), BEFORE calling `wire.write(bytes)`.
- `FakePTYHandle.resize(_:token:)` and `FakeTerminalPTYTransport.resize(_:token:)` likewise enforce `requiredControllerArbitrationEpoch`.
- Added deterministic real-socket `onBeforeWireWrite` regression `TerminalAuthoritativeSizeAdmissionTests.testOnBeforeWireWriteSharedModeDemotionAndABABlockInFlightForcedPromotionResize`:
  - **6A**: Shared-mode demotion (`controller(shared, epoch 2) -> observer(shared, epoch 3)`, keeping `canWrite == true` and `permissionRevocationSeq` unchanged) during `onBeforeWireWrite` -> proves ZERO resize bytes hit wire (sentinel `.data` `"S"` arrives first), `attachment.size` remains `80x24`, and `lastSubmittedResizeRevision` remains `0`.
  - **6B**: `controller(shared, epoch 2) -> observer(shared, epoch 3) -> controller(shared, epoch 4)` ABA during `onBeforeWireWrite` while Core `parserQueue` is suspended -> proves epoch-2 stale forced sync rejects with 0 wire bytes, `attachment.size == 80x24`, and `lastSubmittedResizeRevision == 0`; resuming Core then submits the single fresh epoch-4 resize cleanly (`resizeHookCalls == 2`).

## Review Output Format
1. Start with `VERDICT: APPROVE` or `VERDICT: REQUEST_CHANGES` and `P0: X | P1: Y | P2: Z`.
2. Re-verify the Round 4 P1 fix and check whether any new P0/P1/P2 defect was introduced.
3. Confirm: TERM-size-A protected files modified = 0, every non-upstream modified/new Swift file <= 500 lines (excluding pre-existing upstream `Terminal.swift`), and no files modified during review.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll check the ownership requirement from admission through wire submission, then verify the regression tests, file limits, and working tree with read-only commands.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "test -d .codegraph && echo indexed; cat docs/refactor/PLAN.md | grep -E '"'^#|TERM-size'"' | tail -25; head -15 docs/refactor/TASKS.md; git --no-optional-locks status --short | shasum; git log -4 --oneline; head -30 docs/refactor/dispatch/TERM-size-B-review-r4-codex.last.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 4164ms:
### 2.2 解析与渲染
### 2.3 滚动
### 2.4 「断线无感」= 用户不用猜（P2-07 与第 5 阶段落实）
### 验收门（2026-12-12 全项目审阅后拆分）
### 验证
## 阶段 3 · Agent CLI 适配层：5 个引擎一等支持（约 3–4 周）
### 目标架构
### 3.0 契约前置与执行顺序（2026-12-12 全项目审阅后补）
### 3.1 启动路径收敛为两种，且都经过 SessionManager
### 3.2 远端主机 Agent
### 3.3 唯一审批链（含手机）
### 3.4 配额与续跑
### 验证
## 阶段 4 · Bots 与编排 + 操作页面（对标 Orca，约 5–6 周）
### 4.00 里程碑与顺序（2026-12-12 全项目审阅后调整）
### 4.0 删除半成品（在 P4-01 契约之后）
### 4.1 核心领域模型（Go netd 持有，SQLite；先过接口审查）
### 4.2 对标 Orca 的功能清单（独立实现；如复用 Orca 代码须保留其 MIT 版权声明）
### 4.3 操作页面（本阶段内完成，按第 5 节流程：说明 → 原型 → 设计审查 → 实现 → 截图；第 5 阶段只做全局打磨）
### 验证
## 阶段 5 · 整体页面调整（约 2–3 周）
### 验证
## 关键文件索引（执行方起点）
## 端到端总验收（第 5 阶段后）
## 故障验收矩阵（跨阶段持续回归，2026-12-12 全项目审阅后补）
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
git: error: couldn't create cache file '/tmp/xcrun_db-FgcRGls0' (errno=Operation not permitted)
2026-12-25 22:35:44.285 xcodebuild[93786:118568227]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:35:44.418 xcodebuild[93786:118568222] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-b2Rwatkr' (errno=Operation not permitted)
2026-12-25 22:35:45.012 xcodebuild[93791:118568289]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:35:45.147 xcodebuild[93791:118568269] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
24517a4ae82747014289e10f8cb698f8bb63fad7  -
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-ji9GOQ8D' (errno=Operation not permitted)
2026-12-25 22:35:46.446 xcodebuild[93809:118568428]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:35:46.579 xcodebuild[93809:118568427] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-sTfhU5gZ' (errno=Operation not permitted)
2026-12-25 22:35:47.177 xcodebuild[93814:118568500]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:35:47.309 xcodebuild[93814:118568499] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
4b40f023 Merge refactor/term-size-a (TERM-size-A)
b79f3165 test(mesh): add deterministic outputSize tests and TERM-size-A review records
5329010a feat(ptyhost,connsvc): unify Session.CommitSize and ordered outputSize publishing
73b72045 feat(proto,conn,connsvc): add outputSize PTY control frame and pty.outputSize capability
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

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "tail -12 docs/refactor/dispatch/TERM-size-B-review-r4-codex.last.md; rg -n '禁止|size-A|保护' docs/refactor/cards/TERM-size-B.md; cd Packages/SSHMonKit/Sources/SSHMonCore;  cat -n Terminal/TerminalSessionTransportWriter.swift | sed -n '120,330p'; rg -n 'arbitrationEpoch|requiredController|canSendResize|onBeforeWireWrite|wire.write' Terminal/TerminalSession{InputGate,AdmissionTypes}.swift Connection/AirTTY{PTYActivity,TerminalAttachment+Input}.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
| Check | Result |
|---|---|
| Protected TERM-size-A tracked changes | **0** — `git diff HEAD --exit-code` returned 0 |
| Protected TERM-size-A untracked files, including ignored inventory | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files exceeding 500 lines | **0** |
| Upstream `Terminal.swift` | 7,519 lines, exclusively the two required DECCOLM guards |
| Files modified during review | **0** — initial and final Git status fingerprints match |

This was a read-only source and regression-test inspection. I did not execute builds, tests or Metal captures.

**Final disposition:** Four Round 3 findings are closed. P1 #2 remains open at the in-flight transport boundary.rg: docs/refactor/cards/TERM-size-B.md: IO error for operation on docs/refactor/cards/TERM-size-B.md: No such file or directory (os error 2)
   120	                && permissionEpoch == state.deliveredPermissionEpoch
   121	        }
   122	    }
   123	
   124	    private struct FailedResizeAttempt: Sendable, Equatable {
   125	        let layoutRevision: UInt64
   126	        let stamp: WriteAdmissionStamp
   127	        let requiredControllerArbitrationEpoch: UInt64?
   128	    }
   129	
   130	    private struct ControllerSyncObligation: Sendable, Equatable {
   131	        let id: UInt64
   132	        let target: ControllerTarget
   133	    }
   134	
   135	    private struct ResizeQueueState: Sendable {
   136	        /// Explicit live local resize intent bound to an online connection identity (needed so live
   137	        /// shared-writer resizes submit while offline/reconnect shared-observer revisions never do).
   138	        var explicitLocalResize: LiveConnectionTarget?
   139	        var nextObligationID: UInt64 = 0
   140	        /// Sole owner of forced `observer -> controller` promotion synchronization. Retained across
   141	        /// transient failures (e.g., lagged `replayLeg`) and retired immediately when submitted or
   142	        /// when controller ownership ends (including `controller -> shared observer` demotion).
   143	        var controllerObligation: ControllerSyncObligation?
   144	        var lastFailed: FailedResizeAttempt?
   145	        var inFlight = false
   146	        var closed = false
   147	        var consumerWaiter: CheckedContinuation<Void, Never>?
   148	        var drainWaiters: [CheckedContinuation<Void, Never>] = []
   149	
   150	        mutating func pruneStaleState(using admissionState: ResizeAdmissionState) {
   151	            if let obligation = controllerObligation {
   152	                if admissionState.isTerminated || admissionState.isHistoryOnly
   153	                    || !obligation.target.matches(admissionState) {
   154	                    controllerObligation = nil
   155	                }
   156	            }
   157	            if let explicit = explicitLocalResize {
   158	                if admissionState.isTerminated || admissionState.isHistoryOnly
   159	                    || !explicit.matches(admissionState)
   160	                    || admissionState.localLayoutRevision == admissionState.lastSubmittedResizeRevision {
   161	                    explicitLocalResize = nil
   162	                }
   163	            }
   164	        }
   165	
   166	        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
   167	            pruneStaleState(using: admissionState)
   168	            guard !closed, !admissionState.isTerminated, !admissionState.isHistoryOnly else {
   169	                explicitLocalResize = nil
   170	                return nil
   171	            }
   172	            let isController = admissionState.parsedRole == .controller
   173	                && admissionState.deliveredRole == .controller
   174	                && admissionState.parsedArbitrationEpoch > 0
   175	                && admissionState.parsedArbitrationEpoch == admissionState.deliveredArbitrationEpoch
   176	            let activeObligationID = isController ? controllerObligation?.id : nil
   177	            let controllerHasUnsubmitted = isController
   178	                && admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision
   179	            let needsSend = (activeObligationID != nil) || controllerHasUnsubmitted || (explicitLocalResize != nil)
   180	            guard needsSend else { return nil }
   181	            // Controller resizes (forced promotion, reconciliation, or live) always carry their originating
   182	            // controller arbitration epoch through final wire admission; explicit live shared-writer resizes
   183	            // (`!isController`) retain ordinary writable semantics (`nil`).
   184	            let requiredControllerEpoch: UInt64? = isController ? admissionState.parsedArbitrationEpoch : nil
   185	            guard let admission = admissionState.deliveredSnapshot.capture(
   186	                .resize(controllerArbitrationEpoch: requiredControllerEpoch),
   187	                from: admissionState.parsed
   188	            ),
   189	                  let liveTarget = LiveConnectionTarget(recording: admissionState) else {
   190	                return nil
   191	            }
   192	            if let failed = lastFailed,
   193	               failed.layoutRevision == admissionState.localLayoutRevision,
   194	               failed.stamp == admission.stamp,
   195	               failed.requiredControllerArbitrationEpoch == requiredControllerEpoch {
   196	                explicitLocalResize = nil
   197	                return nil
   198	            }
   199	            return AdmittedResize(
   200	                size: admissionState.latestLocalLayoutSize,
   201	                layoutRevision: admissionState.localLayoutRevision,
   202	                admission: admission,
   203	                liveTarget: liveTarget,
   204	                requiredControllerArbitrationEpoch: requiredControllerEpoch,
   205	                obligationID: activeObligationID
   206	            )
   207	        }
   208	
   209	        mutating func takeWakeups(ready: Bool) -> [CheckedContinuation<Void, Never>] {
   210	            var wakeups: [CheckedContinuation<Void, Never>] = []
   211	            if !inFlight && (closed || !ready) && !drainWaiters.isEmpty {
   212	                wakeups.append(contentsOf: drainWaiters)
   213	                drainWaiters.removeAll(keepingCapacity: true)
   214	            }
   215	            if (closed || ready), let parked = consumerWaiter {
   216	                consumerWaiter = nil
   217	                wakeups.append(parked)
   218	            }
   219	            return wakeups
   220	        }
   221	    }
   222	
   223	    private let transport: any TerminalPTYTransport
   224	    private let inputGate: TerminalSessionInputGate
   225	    let writes: TerminalSessionWriteQueue
   226	    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeQueueState())
   227	    private let detachTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
   228	    private let writeTask: Task<Void, Never>
   229	    private let resizeTask: Task<Void, Never>
   230	
   231	    init(transport: any TerminalPTYTransport, inputGate: TerminalSessionInputGate) {
   232	        self.transport = transport
   233	        self.inputGate = inputGate
   234	        let writes = TerminalSessionWriteQueue(gate: inputGate)
   235	        self.writes = writes
   236	        let resizeLock = self.resizeLock
   237	
   238	        self.writeTask = Task.detached(priority: .userInitiated) {
   239	            while let entry = await writes.next() {
   240	                let token = inputGate.token(for: entry.admission)
   241	                if let delivery = entry.delivery {
   242	                    let bound = TerminalWriteToken(
   243	                        handleID: token.handleID,
   244	                        generation: token.generation,
   245	                        replayLeg: token.replayLeg
   246	                    ) {
   247	                        writes.isActive(delivery.id) && token.isCurrent()
   248	                    }
   249	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: bound)
   250	                    do {
   251	                        let sent = try await input.submit(to: transport)
   252	                        writes.didWrite(sent ? .written(bytes: entry.data.count) : .rejected(.notSent))
   253	                    } catch {
   254	                        let failure = error as? AirTTYConnError ?? .init(code: .internal, message: error.localizedDescription)
   255	                        writes.didWrite(.indeterminate(failure))
   256	                    }
   257	                } else {
   258	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: token)
   259	                    // Interactive feedback comes from transport events. Replies are best effort.
   260	                    do { try await input.submit(to: transport) } catch { }
   261	                    writes.didWrite(nil)
   262	                }
   263	            }
   264	        }
   265	
   266	        self.resizeTask = Task.detached(priority: .userInitiated) {
   267	            while let request = await Self.nextResize(lock: resizeLock, inputGate: inputGate) {
   268	                let token = inputGate.token(for: request.admission)
   269	                let sent: Bool
   270	                if token.isCurrent() {
   271	                    sent = await transport.resize(request.size, token: token)
   272	                    if sent {
   273	                        inputGate.markResizeSubmitted(revision: request.layoutRevision)
   274	                    }
   275	                } else {
   276	                    sent = false
   277	                }
   278	                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   279	                    state.inFlight = false
   280	                    if sent {
   281	                        state.lastFailed = nil
   282	                        if let fulfilled = request.obligationID,
   283	                           state.controllerObligation?.id == fulfilled {
   284	                            state.controllerObligation = nil
   285	                        }
   286	                    } else {
   287	                        state.lastFailed = FailedResizeAttempt(
   288	                            layoutRevision: request.layoutRevision,
   289	                            stamp: request.admission.stamp,
   290	                            requiredControllerArbitrationEpoch: request.requiredControllerArbitrationEpoch
   291	                        )
   292	                    }
   293	                    let admissionState = inputGate.resizeAdmissionState()
   294	                    if state.explicitLocalResize == nil,
   295	                       admissionState.localLayoutRevision > request.layoutRevision,
   296	                       let liveTarget = LiveConnectionTarget(recording: admissionState),
   297	                       liveTarget == request.liveTarget {
   298	                        // A newer live local resize arrived on the same online connection while in-flight.
   299	                        state.explicitLocalResize = liveTarget
   300	                    }
   301	                    let ready = state.resolve(using: admissionState) != nil
   302	                    return state.takeWakeups(ready: ready)
   303	                }
   304	                for waiter in wakeups { waiter.resume() }
   305	            }
   306	        }
   307	        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
   308	    }
   309	
   310	    @discardableResult
   311	    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
   312	        writes.enqueueReply(data, admission: admission)
   313	    }
   314	
   315	    /// Arms an explicit live local resize bound strictly to the current online connection identity
   316	    /// (offline or pre-disconnect shared-observer revisions never survive reconnect).
   317	    func notifyLocalLayoutChanged() {
   318	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   319	            guard !state.closed else { return [] }
   320	            let admissionState = inputGate.resizeAdmissionState()
   321	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
   322	            if let liveTarget = LiveConnectionTarget(recording: admissionState) {
   323	                state.explicitLocalResize = liveTarget
   324	            }
   325	            let ready = state.resolve(using: admissionState) != nil
   326	            return state.takeWakeups(ready: ready)
   327	        }
   328	        for waiter in wakeups { waiter.resume() }
   329	    }
   330	
Connection/AirTTYPTYActivity.swift:435:                            replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch) else { return false }
Connection/AirTTYPTYActivity.swift:459:        let previous = writeTail; writeID &+= 1; let id = writeID; let onBeforeWrite = readHooks?.onBeforeWireWrite
Connection/AirTTYPTYActivity.swift:466:                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)
Connection/AirTTYPTYActivity.swift:470:                guard canSendResize(resizeAuth) else { return SendOutcome.permissionRevoked }
Connection/AirTTYPTYActivity.swift:477:            try await wire.write(bytes)
Terminal/TerminalSessionInputGate.swift:8:    var arbitrationEpoch: UInt64 = 0
Terminal/TerminalSessionInputGate.swift:23:            arbitrationEpoch = 0
Terminal/TerminalSessionInputGate.swift:33:            if let connectionEpoch = control.arbitrationEpoch {
Terminal/TerminalSessionInputGate.swift:34:                arbitrationEpoch = connectionEpoch
Terminal/TerminalSessionInputGate.swift:36:                arbitrationEpoch &+= 1
Terminal/TerminalSessionInputGate.swift:88:                arbitrationEpoch: delivered.arbitrationEpoch
Terminal/TerminalSessionInputGate.swift:207:                parsedArbitrationEpoch: state.parsed.arbitrationEpoch,
Terminal/TerminalSessionInputGate.swift:211:                deliveredArbitrationEpoch: state.delivered.arbitrationEpoch,
Terminal/TerminalSessionInputGate.swift:239:            let previousParsedArbitration = state.parsed.arbitrationEpoch
Terminal/TerminalSessionInputGate.swift:245:                || previousParsedArbitration != state.parsed.arbitrationEpoch
Terminal/TerminalSessionInputGate.swift:317:        let requiredControllerEpoch: UInt64?
Terminal/TerminalSessionInputGate.swift:319:            requiredControllerEpoch = epoch
Terminal/TerminalSessionInputGate.swift:321:            requiredControllerEpoch = nil
Terminal/TerminalSessionInputGate.swift:327:            requiredControllerArbitrationEpoch: requiredControllerEpoch
Terminal/TerminalSessionInputGate.swift:364:            return TerminalControlAdmission(target: target, role: role, arbitrationEpoch: cursor.arbitrationEpoch)
Terminal/TerminalSessionAdmissionTypes.swift:49:    let arbitrationEpoch: UInt64
Terminal/TerminalSessionAdmissionTypes.swift:76:    let arbitrationEpoch: UInt64
Terminal/TerminalSessionAdmissionTypes.swift:109:        case .resize(let requiredControllerEpoch):
Terminal/TerminalSessionAdmissionTypes.swift:113:            if let requiredControllerEpoch {
Terminal/TerminalSessionAdmissionTypes.swift:114:                guard role == .controller, arbitrationEpoch == requiredControllerEpoch else { return .notWritable }
Connection/AirTTYTerminalAttachment+Input.swift:5:/// even when the wire writer is suspended behind another frame.
Connection/AirTTYTerminalAttachment+Input.swift:11:    let arbitrationEpoch: UInt64
Connection/AirTTYTerminalAttachment+Input.swift:20:        arbitrationEpoch: UInt64,
Connection/AirTTYTerminalAttachment+Input.swift:28:        self.arbitrationEpoch = arbitrationEpoch
Connection/AirTTYTerminalAttachment+Input.swift:40:        arbitrationEpoch: UInt64
Connection/AirTTYTerminalAttachment+Input.swift:43:            && self.replayLeg == replayLeg && self.arbitrationEpoch == arbitrationEpoch
Connection/AirTTYTerminalAttachment+Input.swift:110:                && existing.arbitrationEpoch == expectedArbitrationEpoch {
Connection/AirTTYTerminalAttachment+Input.swift:116:                || expectedArbitrationEpoch > existing.arbitrationEpoch
Connection/AirTTYTerminalAttachment+Input.swift:124:            arbitrationEpoch: expectedArbitrationEpoch,
Connection/AirTTYTerminalAttachment+Input.swift:138:    func canSendResize(_ auth: ResizeAuth) -> Bool {
Connection/AirTTYTerminalAttachment+Input.swift:143:        if let requiredEpoch = auth.token.requiredControllerArbitrationEpoch {
Connection/AirTTYTerminalAttachment+Input.swift:145:                  splitter.arbitrationEpoch == requiredEpoch else { return false }
Connection/AirTTYTerminalAttachment+Input.swift:160:        guard canSendResize(auth) else { return false }

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "ls docs/refactor/dispatch/TERM-size-B* | head; rg -n 'requiredControllerArbitrationEpoch|testOnBeforeWireWriteShared' --glob '*.swift'; cd Packages/SSHMonKit/Sources/SSHMonCore;  sed -n '330,355p;416,445p' Terminal/TerminalSessionTransportWriter.swift; sed -n '138,172p' Connection/AirTTYTerminalAttachment+Input.swift; sed -n '459,479p' Connection/AirTTYPTYActivity.swift; rg -n 'arbitrationEpoch' Connection/*Splitter*; ls /Applications/Xcode.app/Contents/Developer/usr/bin/git" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
docs/refactor/dispatch/TERM-size-B-review-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-codex.md
docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r2-codex.md
docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r3-codex.md
docs/refactor/dispatch/TERM-size-B-review-r4-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r4-codex.md
docs/refactor/dispatch/TERM-size-B-review-r5-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r5-codex.md
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift:143:        if let requiredEpoch = auth.token.requiredControllerArbitrationEpoch {
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:368:            let controllerEpochOK: Bool = if let requiredEpoch = token.requiredControllerArbitrationEpoch {
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:383:            if let requiredEpoch = token.requiredControllerArbitrationEpoch {
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift:140:        if let requiredEpoch = token.requiredControllerArbitrationEpoch {
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:327:            requiredControllerArbitrationEpoch: requiredControllerEpoch
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:30:        let requiredControllerArbitrationEpoch: UInt64?
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:127:        let requiredControllerArbitrationEpoch: UInt64?
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:195:               failed.requiredControllerArbitrationEpoch == requiredControllerEpoch {
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:204:                requiredControllerArbitrationEpoch: requiredControllerEpoch,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:290:                            requiredControllerArbitrationEpoch: request.requiredControllerArbitrationEpoch
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift:32:    public let requiredControllerArbitrationEpoch: UInt64?
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift:39:        requiredControllerArbitrationEpoch: UInt64? = nil,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift:45:        self.requiredControllerArbitrationEpoch = requiredControllerArbitrationEpoch
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:399:    func testOnBeforeWireWriteSharedModeDemotionAndABABlockInFlightForcedPromotionResize() async throws {

    /// Requests syncing the latest local layout size to the host on the current confirmed controller.
    /// `force: true` creates the sole `controllerObligation` for `observer -> controller` promotions so
    /// the host converges even if `localLayoutRevision` was previously submitted, and retires immediately
    /// if controller ownership ends before submission.
    func requestControllerLayoutSync(force: Bool) {
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { return [] }
            let admissionState = inputGate.resizeAdmissionState()
            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
            if force, let controllerTarget = ControllerTarget(recording: admissionState) {
                state.nextObligationID &+= 1
                state.controllerObligation = ControllerSyncObligation(
                    id: state.nextObligationID,
                    target: controllerTarget
                )
                state.lastFailed = nil
            }
            let ready = state.resolve(using: admissionState) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
    }

    private func reevaluatePending() {
        writes.purge()

        if let detachTask = detachTaskLock.withLock({ $0 }) {
            await detachTask.value
        }
    }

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
                state.explicitLocalResize = nil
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
    func canSendResize(_ auth: ResizeAuth) -> Bool {
        guard !Task.isCancelled, !stopped, !deliveryGate.isCancelled, canWrite,
              auth.revocationSeq == permissionRevocationSeq,
              auth.token.replayLeg == splitter.replayLeg,
              auth.token.handleID == deliveryGate.clientInstanceID else { return false }
        if let requiredEpoch = auth.token.requiredControllerArbitrationEpoch {
            guard splitter.controlState.role == .controller,
                  splitter.arbitrationEpoch == requiredEpoch else { return false }
        }
        guard auth.token.isCurrent() else { return false }
        if let expectedGen = auth.token.generation {
            guard expectedGen == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return false }
        }
        return true
    }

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
        let previous = writeTail; writeID &+= 1; let id = writeID; let onBeforeWrite = readHooks?.onBeforeWireWrite
        let task = Task { [wire] in
            _ = try await previous?.value; try Task.checkCancellation()
            if let onBeforeWrite { await onBeforeWrite(frameType, payload) }
            if let claim {
                guard !stopped, !deliveryGate.isCancelled,
                      claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)
                else { return SendOutcome.discarded }
            }
            if let resizeAuth {
                guard canSendResize(resizeAuth) else { return SendOutcome.permissionRevoked }
            }
            if let generation {
                guard !Task.isCancelled, inputState == .open, !handoffState.isUnreleased else { return SendOutcome.discarded }
                guard generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return SendOutcome.staleGeneration }
                guard canWrite, revocationSeq.map({ $0 == permissionRevocationSeq }) ?? true else { return SendOutcome.permissionRevoked }
            }
            try await wire.write(bytes)
            if isHandoff, !handoffState.chunks.isEmpty { handoffState.retireFirst(flushed: true) }
            return SendOutcome.sent
32:    private(set) var arbitrationEpoch: UInt64 = 1
77:        stampedInitial.arbitrationEpoch = 1
201:            arbitrationEpoch &+= 1
204:        stampedControl.arbitrationEpoch = arbitrationEpoch
246:            arbitrationEpoch &+= 1
251:        next.arbitrationEpoch = arbitrationEpoch
295:                    arbitrationEpoch &+= 1
297:                updated.arbitrationEpoch = arbitrationEpoch
/Applications/Xcode.app/Contents/Developer/usr/bin/git

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "rg -n 'protected|size-A|mesh/' docs/refactor/dispatch/TERM-size-B-review-codex.md; sed -n '399,500p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift; cd Packages/SSHMonKit/Sources/SSHMonCore;  sed -n '191,205p;238,252p;287,300p' Connection/*Splitter*.swift; sed -n '65,121p' Terminal/TerminalSessionTransportWriter.swift; rg -n 'requestControllerLayoutSync'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
31:- Lockstep contract docs included in B: `mesh/conn/WIRE.md`, `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`, `mesh/conn/pty_contract_test.go`.
34:Review the ENTIRE uncommitted `TERM-size-B` change set on top of merge commit `HEAD` (`4b40f023`, which merged `TERM-size-A` `b79f3165`):
37:  1. `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`
44:- Confirm ZERO TERM-size-A files were modified (`mesh/proto/*`, `mesh/ptyhost/*`, `mesh/connsvc/*`, `mesh/conn/wire_pty.go`, `mesh/conn/testdata/contract/p2-{09,11}/hello*.json`).
84:| agy（Go / 协议侧实现，2026-12-08 起由用户在 agy 中统一调度） | `mesh/**`（conn、sshcore、netd、agent、server、cmd、worktree、diff）、`scripts/*.sh` 中 Go 相关、Go 测试与基准 | `App/**`、`Packages/**` |
85:| Antigravity agy（Swift / 渲染 / 页面侧） | `App/**`、`Packages/SSHMonKit/**`、`Packages/SwiftTerm/**`、`docs/refactor/design/**` | `mesh/**` |
151:1. **大量功能只有界面**：Worktree 的 create/sleep/wake/close 回调从未赋值，创建只插入假路径（`App/macOS/Workbench/Worktree/WorktreeWorkbenchStore.swift:76`）；Autopilot 的 `startRunHandler/launchRaceHandler/cancelRunHandler` 未赋值，Go `autopilot.Engine` 无生产调用；DAG 只记账不启动 Agent（`mesh/dispatch/dag.go:704`）；iOS 审批收件箱无人写入（netd 从不 POST `/api/v1/events/ingest`），iOS 调用的 `/api/v1/autopilot/runs` 服务端不存在；`sshcore.ReverseHookTunnel` 无调用方。
155:5. **测试**：Go 1 个稳定失败（`mesh/server` `TestInboxAndAPNsReviewHardeningRegressions`），macOS App 至少 2 个失败（`testForkPTY…`、`testCommandPaletteSnippets…`，后者因 ⌘K 被 Bot 占用而过期）。
231:**保证强度 = 本机终端**：调整尺寸瞬间已产生、尚在途中的字节按旧尺寸解析，由程序收到 SIGWINCH 后重绘收敛——本机终端模拟器同样如此。不追求「逐字节按产生时尺寸」：标准 SSH 的 `window-change` 无远端确认，无法做到（Codex 复审 `dispatch/TERM-size-A-card-codex.last.md`，Claude 裁定）。
254:- **执行顺序**：严格串行 **`TERM-size-A (Rework 1 审查通过)` → `TERM-size-B` → `TERM-size-C`**
255:  - 不可单独将 `TERM-size-A` 合入 `main`（新增 `"pty.outputSize"` 会导致未改 Swift 的 9 项 `SSHMonKit` 用例失败）；B 应在已通过审查的 `refactor/term-size-a`（及已合入的 `MAC-restore-control`）之上建分支并与 A 一并过双轨门禁。
406:4. **第 20 份黄金契约文件与 `WIRE.md` 归属**：确认 `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`（及 `ConnectionContractRegistry.swift` 登记）和 `mesh/conn/WIRE.md` 是在 A+B 联调前由 Claude 接口提交补齐，还是放入 B 的白名单统一提交？
436:- **执行顺序**：严格串行 **`TERM-size-A (Rework 1 审查通过)` → `TERM-size-B` → `TERM-size-C`**
437:  - 不可单独将 `TERM-size-A` 合入 `main`（新增 `"pty.outputSize"` 会导致未改 Swift 的 9 项 `SSHMonKit` 用例失败）；B 应在已通过审查的 `refactor/term-size-a`（及已合入的 `MAC-restore-control`）之上建分支并与 A 一并过双轨门禁。
584: M mesh/conn/WIRE.md
585: M mesh/conn/pty_contract_test.go
604:?? docs/refactor/dispatch/TERM-size-A-card-codex.last.md
605:?? docs/refactor/dispatch/TERM-size-A-card-codex.md
608:?? mesh/conn/testdata/contract/p2/pty.control.outputSize.json
6857:diff --git a/mesh/conn/WIRE.md b/mesh/conn/WIRE.md
6859:--- a/mesh/conn/WIRE.md
6860:+++ b/mesh/conn/WIRE.md
6897:diff --git a/mesh/conn/pty_contract_test.go b/mesh/conn/pty_contract_test.go
6899:--- a/mesh/conn/pty_contract_test.go
6900:+++ b/mesh/conn/pty_contract_test.go
6967:/bin/zsh -lc 'cat mesh/conn/testdata/contract/p2/pty.control.outputSize.json' in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
7639:/bin/zsh -lc "cat Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift; rg -n 'ClaimControl|ControlDenied' mesh/ptyhost | head -20; nl -ba App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift | sed -n '75,194p'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
7824:mesh/ptyhost/arbitration_test.go:48:		return c.Type == proto.PTYControlDenied
7825:mesh/ptyhost/arbitration_test.go:89:		return c.Type == proto.PTYControlDenied
7826:mesh/ptyhost/arbitration_test.go:112:func TestMultiAttachClaimControlHandoffAndResizeAdoption(t *testing.T) {
7827:mesh/ptyhost/arbitration_test.go:145:	if err := iosCli.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
7828:mesh/ptyhost/arbitration_test.go:173:		return c.Type == proto.PTYControlDenied
7829:mesh/ptyhost/arbitration_test.go:222:		Type:                 proto.PTYControlClaimControl,
7830:mesh/ptyhost/clause5_role_test.go:106:	if err := phone1.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
7831:mesh/ptyhost/clause6_close_test.go:177:		case proto.PTYControlDenied:
7832:mesh/ptyhost/clause6_close_test.go:266:	if err := obs2.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
7833:mesh/ptyhost/close_feedback_test.go:146:func TestPTYRoleDemotionRacingWithCloseDeliversControlDenied(t *testing.T) {
7834:mesh/ptyhost/close_feedback_test.go:181:			if err := devB.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
7835:mesh/ptyhost/attach_input.go:80:		s.enqueueControlDeniedLocked(a, reason, false)
7836:mesh/ptyhost/arbitration.go:180:func (s *Session) enqueueControlDeniedLocked(att *ptyAttachment, reason string, isClose bool) {
7837:mesh/ptyhost/arbitration.go:186:		Type:                 proto.PTYControlDenied,
7838:mesh/ptyhost/arbitration.go:225:	case proto.PTYControlClaimControl:
7839:mesh/ptyhost/arbitration.go:304:			s.enqueueControlDeniedLocked(att, "only the active controller can change writeMode", false)
7840:mesh/ptyhost/transport_fixes_test.go:125:		return c.Type == proto.PTYControlDenied && c.ControllerID == 0
7841:mesh/ptyhost/transport_fixes_test.go:191:		return c.Type == proto.PTYControlDenied
7842:mesh/ptyhost/size_test.go:714:		Type: proto.PTYControlClaimControl, Cols: 120, Rows: 40,
7967:I confirmed the merge parents and found no changes in the protected TERM-size-A paths. I’m checking two counterexamples now, one where a claim is sent before promotion and another where a reset leaves the previous grid active.
7971:/bin/zsh -lc "sed -n '26,39p' /tmp/airtty-term-size-bc-final-specs.md; sed -n '223,278p' mesh/ptyhost/arbitration.go; cd Packages/SSHMonKit/Sources/SSHMonCore; nl -ba Connection/AirTTYPTYActivity.swift | sed -n '382,495p'; nl -ba Terminal/TerminalSessionTransportWriter.swift | sed -n '152,185p;285,330p'; rg -n 'initialControl|session.control' Connection/AirTTY*swift; cd ../../../..; head -75 App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift; rg -n 'columns =|rows =|var columns|var rows|sizeChanged|gridSize' App/macOS/Terminal/Session; rg -n 'func test|sleep|yield|try\\?' App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
18803:// MARK: - Frozen Protocol Constants (P1-00 §7 & §8 / mesh/conn/wire.go)
18805:/// 连接层二进制/文本流帧与 SSE 常量（与 `mesh/conn/wire.go` 及 `interfaces.go` 一一对应）。
28714:/bin/zsh -lc "cat 'Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift';cat 'Packages/SwiftTerm/Sources/SwiftTerm/TerminalOptions.swift';cat 'mesh/conn/pty_contract_test.go'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
36345:	"sshmon/mesh/conn"
36346:	"sshmon/mesh/proto"
37392:**Counterexample:** A currentness closure re-enters a lock-protected fake property, causing a nonrecursive lock deadlock. Separately, an unstamped control request can pass a fake admission check that production would reject.
37428:- **Zero TERM-size-A protected files were modified.**
37591:**Counterexample:** A currentness closure re-enters a lock-protected fake property, causing a nonrecursive lock deadlock. Separately, an unstamped control request can pass a fake admission check that production would reject.
37627:- **Zero TERM-size-A protected files were modified.**
    func testOnBeforeWireWriteSharedModeDemotionAndABABlockInFlightForcedPromotionResize() async throws {
        // 6A. Shared-mode demotion while forced promotion sync is paused at `onBeforeWireWrite`:
        // `canWrite` stays true & `permissionRevocationSeq` unchanged, yet 0 resize bytes hit wire, size=80x24, rev=0.
        try await withAttachmentServer { server in
            let ep = "sh-demote"
            await server.enqueue(scriptEvents, .stream(epoch: ep, try AttachmentWireFixture.sseSnapshot(epoch: ep)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-sd", ticket: "tsd"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-sd", replayFrom: 0, replayUntil: 0, role: "observer", writeMode: "shared", controllerDeviceName: "Other") + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tsd", .upgrade(head, allowClientDisconnect: true))

            let parked = ConnectionScriptGate(); let release = ConnectionScriptGate()
            defer { parked.release(); release.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.resize {
                    parked.release()
                    do { try await release.wait("release shared-demote resize", timeout: .seconds(5)) } catch { XCTFail("barrier failed: \(error)") }
                }
            }))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: ep)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24), term: "xterm", requestContext: .init(source: .background))
            let core = TerminalSessionCore(transport: attachment, appearance: makeIsolatedAppearance(), checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: TerminalSize(cols: 80, rows: 24))
            core.start(); core.resize(TerminalSize(cols: 120, rows: 40))
            try await withAirTTYTestDeadline("attached as shared observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer || !core.state.canWrite { try Task.checkCancellation(); await Task.yield() }
            }
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tsd", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await parked.wait("forced promotion resize parked", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "Other"))
            try await withAirTTYTestDeadline("core observed shared-mode demotion", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            release.release(); await core.driver.writer.drain()
            let sizeAfterDemote = await attachment.size
            XCTAssertEqual(sizeAfterDemote, TerminalSize(cols: 80, rows: 24), "Demoted forced sync must not mutate attachment.size")
            XCTAssertEqual(core.driver.inputGate.resizeAdmissionState().lastSubmittedResizeRevision, 0, "Demoted forced sync must not advance submitted revision")
            core.send(.text("S"))
            let (firstType, firstPayload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(firstType, AirTTYPTYFrame.data, "ZERO resize bytes may precede sentinel frame after shared-mode demotion")
            XCTAssertEqual(firstPayload, Data("S".utf8))
            await core.detach()
        }

        // 6B. Controller -> shared observer -> controller ABA while forced sync (epoch 2) is paused at onBeforeWireWrite:
        // Activity reaches epoch 4 (role=.controller, canWrite=true) while Core parserQueue is suspended ->
        // epoch 2 stale sync MUST reject (0 bytes, 80x24, rev 0); resuming Core then emits single fresh epoch 4 resize!
        try await withAttachmentServer { server in
            let ep = "sh-aba"
            await server.enqueue(scriptEvents, .stream(epoch: ep, try AttachmentWireFixture.sseSnapshot(epoch: ep)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-saba", ticket: "tsaba"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-saba", replayFrom: 0, replayUntil: 0, role: "observer", writeMode: "shared", controllerDeviceName: "Other") + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tsaba", .upgrade(head, allowClientDisconnect: true))

            let parked = ConnectionScriptGate(); let release = ConnectionScriptGate(); let abaInActivity = ConnectionScriptGate()
            defer { parked.release(); release.release(); abaInActivity.release() }
            let resizeHookCalls = AirTTYTestCounter()
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                l1BufferHooks: .init(onEnqueue: { m in if m.enqueueCount >= 3 { abaInActivity.release() } }),
                onBeforeWireWrite: { frameType, _ in
                    if frameType == AirTTYPTYFrame.resize, resizeHookCalls.increment() == 1 {
                        parked.release()
                        do { try await release.wait("release ABA stale forced resize", timeout: .seconds(5)) } catch { XCTFail("ABA barrier failed: \(error)") }
                    }
                }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: ep)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24), term: "xterm", requestContext: .init(source: .background))
            let core = TerminalSessionCore(transport: attachment, appearance: makeIsolatedAppearance(), checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: TerminalSize(cols: 80, rows: 24))
            core.start(); core.resize(TerminalSize(cols: 120, rows: 40))
            try await withAirTTYTestDeadline("attached as shared observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tsaba", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await parked.wait("epoch-2 forced resize parked", timeout: .seconds(5))

            var suspended = true; core.driver.parserQueue.suspend()
            defer { if suspended { core.driver.parserQueue.resume() } }
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "Other"))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await abaInActivity.wait("Activity processed epoch 3 + epoch 4 ABA", timeout: .seconds(5))

            release.release(); await core.driver.writer.drain()
            let sizeAfterABA = await attachment.size
            XCTAssertEqual(sizeAfterABA, TerminalSize(cols: 80, rows: 24), "ABA-invalidated epoch-2 forced resize must not mutate attachment.size")
            XCTAssertEqual(core.driver.inputGate.resizeAdmissionState().lastSubmittedResizeRevision, 0, "ABA-invalidated epoch-2 forced resize must not advance submitted revision")

            suspended = false; core.driver.parserQueue.resume()
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.resize, "Fresh epoch-4 promotion must emit single resize after Core resumes")
            XCTAssertEqual(try JSONSerialization.jsonObject(with: payload) as? NSDictionary, ["cols": 120, "rows": 40])
            XCTAssertEqual(resizeHookCalls.value, 2, "Attempt 1 rejected by ABA; only attempt 2 (epoch 4) reached wire")
            await core.detach()
        }
    }
}
        replayLeg &+= 1
        recoveryBytes = 0
        pendingGenerations.removeAll(keepingCapacity: true)
        pendingGenerationIndex = 0
        currentOutputGeneration = nil
        pendingSizes.removeAll(keepingCapacity: true)
        pendingSizeIndex = 0
        currentOutputSize = nil

        if message.control.role != controlState.role {
            arbitrationEpoch &+= 1
        }
        var stampedControl = message.control
        stampedControl.arbitrationEpoch = arbitrationEpoch
        controlState = stampedControl
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY presence controlLease")
            }
            lease = rawLease
        } else {
            lease = nil
        }
        let deviceName = payload.controllerDeviceName.flatMap { $0.isEmpty ? nil : $0 }
        if role != controlState.role {
            arbitrationEpoch &+= 1
        }
        var next = AirTTYPTYControlState(
            role: role, writeMode: writeMode, controllerDeviceName: deviceName, controlLease: lease
        )
        next.arbitrationEpoch = arbitrationEpoch
        controlState = next
                deviceName = controlState.controllerDeviceName
            }
            let lease: String? = role == .controller ? controlState.controlLease : nil
            var updated = AirTTYPTYControlState(
                role: role, writeMode: writeMode, controllerDeviceName: deviceName, controlLease: lease
            )
            if updated != controlState {
                if updated.role != controlState.role {
                    arbitrationEpoch &+= 1
                }
                updated.arbitrationEpoch = arbitrationEpoch
                controlState = updated
                events.append(.controlChanged(updated))
            }
            let delivered = state.deliveredSnapshot.current
            return state.deliveredWritable
                && parsed.online && delivered.online
                && connectionEpoch == parsed.connectionEpoch
                && connectionEpoch == delivered.connectionEpoch
                && attachEpoch == parsed.attachEpoch
                && state.deliveredAttachEpoch == attachEpoch
                && handleID == parsed.handleID
                && sessionID == parsed.sessionID
                && permissionEpoch == parsed.permissionEpoch
                && permissionEpoch == state.deliveredPermissionEpoch
        }
    }

    /// Confirmed controller ownership identity bound to its Connection-minted arbitration epoch
    /// (independent of transient reconnects on the same handle, invalidated on any demotion or ABA).
    private struct ControllerTarget: Sendable, Equatable {
        let attachEpoch: UInt64
        let handleID: String?
        let sessionID: String
        let permissionEpoch: UInt64
        let arbitrationEpoch: UInt64

        init?(recording state: ResizeAdmissionState) {
            let parsed = state.parsed
            guard !parsed.isUnattached,
                  let sessionID = parsed.sessionID,
                  state.parsedRole == .controller,
                  state.deliveredRole == .controller,
                  state.parsedArbitrationEpoch > 0,
                  state.parsedArbitrationEpoch == state.deliveredArbitrationEpoch,
                  state.deliveredWritable,
                  state.deliveredAttachEpoch == parsed.attachEpoch,
                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
                return nil
            }
            self.attachEpoch = parsed.attachEpoch
            self.handleID = parsed.handleID
            self.sessionID = sessionID
            self.permissionEpoch = parsed.permissionEpoch
            self.arbitrationEpoch = state.parsedArbitrationEpoch
        }

        func matches(_ state: ResizeAdmissionState) -> Bool {
            let parsed = state.parsed
            return state.parsedRole == .controller
                && state.deliveredRole == .controller
                && arbitrationEpoch == state.parsedArbitrationEpoch
                && arbitrationEpoch == state.deliveredArbitrationEpoch
                && state.deliveredWritable
                && attachEpoch == parsed.attachEpoch
                && state.deliveredAttachEpoch == attachEpoch
                && handleID == parsed.handleID
                && sessionID == parsed.sessionID
                && permissionEpoch == parsed.permissionEpoch
                && permissionEpoch == state.deliveredPermissionEpoch
        }
Terminal/TerminalSessionEventHandler+Size.swift:65:                writer.requestControllerLayoutSync(force: true)
Terminal/TerminalSessionEventHandler+Size.swift:68:                writer.requestControllerLayoutSync(force: false)
Terminal/TerminalSessionTransportWriter.swift:335:    func requestControllerLayoutSync(force: Bool) {

hook: PostToolUse
hook: PostToolUse Completed
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-2Ey1gq/checkout'...
fatal: early EOF
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export PATH=/Applications/Xcode.app/Contents/Developer/usr/bin:$PATH; git diff --name-only HEAD -- mesh; git ls-files --others -- mesh/proto mesh/ptyhost mesh/connsvc mesh/conn/wire_pty.go '"'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json'; (git diff --name-only --diff-filter=ACMRT HEAD; git ls-files --others --exclude-standard) | grep '\\.swift"'$'"' | xargs wc -l | sort -nr | head; (git diff --name-only --diff-filter=ACMRT HEAD; git ls-files --others --exclude-standard) | grep -c '\\.swift"'$'"'; cd Packages/SSHMonKit/Sources/SSHMonCore;  cat Terminal/TerminalSessionEventHandler+Size.swift | head -78; rg -n 'inputGate.update|handle.*Size|reconcile.*Size' Terminal/TerminalSessionEventHandler*; sed -n '228,260p' Terminal/TerminalSessionInputGate.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 50ms:
mesh/conn/WIRE.md
mesh/conn/pty_contract_test.go
   48986 total
    7519 Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
     500 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointDriverTests.swift
     499 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift
     499 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift
     499 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift
     499 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionGoldenRoundTripTests.swift
     498 Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift
     498 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift
     498 Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/main.swift
117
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
Terminal/TerminalSessionEventHandler.swift:156:            handleOutputSizeEvent(cols: cols, rows: rows)
Terminal/TerminalSessionEventHandler+Size.swift:27:    func handleOutputSizeEvent(cols: Int, rows: Int) {
        lock.withLock { $0.onAdmissionChanged = handler }
    }

    // Queue operations take the gate lock. Notify and settle continuations only after
    // unlocking, and let the writer re-read the current snapshot even if notifications overlap.
    private func update<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result {
        let (result, observer, droppedConfig) = lock.withLock {
            state -> (Result, (@Sendable () -> Void)?, CheckedContinuation<TerminalConfigurationResult, Never>?) in
            let previous = state.snapshot()
            let previousParsed = state.parsed.stamp
            let previousParsedRole = state.parsed.role
            let previousParsedArbitration = state.parsed.arbitrationEpoch
            let wasTerminated = state.isTerminated
            let result = change(&state)
            let terminatedNow = !wasTerminated && state.isTerminated
            let dropped = terminatedNow ? state.configuration.close() : nil
            let parsedControlChanged = previousParsedRole != state.parsed.role
                || previousParsedArbitration != state.parsed.arbitrationEpoch
            let notify = (previous != state.snapshot() || previousParsed != state.parsed.stamp || parsedControlChanged || terminatedNow)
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

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cd Packages/SSHMonKit/Sources/SSHMonCore; rg -n 'inputGate\\.|handleControlChanged' Terminal/TerminalSessionEventHandler.swift | head -24; rg -n 'enqueueCount|\\.enqueue\\(' Connection/AirTTYPTY* | head -24; sed -n '357,395p' Testing/FakePTYHandle.swift; sed -n '131,151p' Testing/FakeTerminalPTYTransport.swift; sed -n '97,122p' Terminal/TerminalSessionAdmissionTypes.swift; rg -n 'parsed\\.|func .*arse' Terminal/TerminalSessionInputGate.swift | tail -16" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
16:        return inputGate.canEmitLiveSideEffect
75:                   let reply = inputGate.captureParsed(.reply(generation: segmentShellGeneration)) {
145:        inputGate.observeParsedEvent(event)
213:            handleControlChangedEvent(control)
238:            if allowLiveProbes && !isDetaching && inputGate.canEmitLiveSideEffect && stateGuard.synchronizedOutputDeadline == nil {
384:        ptyOutputIdentity.recordAttachment(info, stamp: inputGate.parsedStamp)
441:        inputGate.markEnded()
    }

    public func resize(_ size: TerminalSize) async throws {
        try lock.airttySync {
            _resizedSizes.append(size)
            if let error = airttyPopFirst(&resizeErrors) { throw error }
        }
    }

    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
        let initial = lock.airttySync {
            let controllerEpochOK: Bool = if let requiredEpoch = token.requiredControllerArbitrationEpoch {
                currentControl.role == .controller && currentArbitrationEpoch == requiredEpoch
            } else { true }
            return (
                eligible: inputState == .active && !_isClosed && currentControl.canWrite && controllerEpochOK
                    && token.handleID == clientInstanceID
                    && token.replayLeg == currentReplayLeg
                    && (token.generation == nil || token.generation == currentShellGeneration),
                generation: currentShellGeneration,
                replayLeg: currentReplayLeg,
                arbitrationEpoch: currentArbitrationEpoch
            )
        }
        guard initial.eligible, token.isCurrent() else { return false }
        return try lock.airttySync {
            if let requiredEpoch = token.requiredControllerArbitrationEpoch {
                guard currentControl.role == .controller, currentArbitrationEpoch == requiredEpoch else { return false }
            }
            guard inputState == .active, !_isClosed, currentControl.canWrite,
                  token.handleID == clientInstanceID,
                  currentReplayLeg == initial.replayLeg,
                  currentShellGeneration == initial.generation,
                  currentArbitrationEpoch == initial.arbitrationEpoch else { return false }
            _resizedSizes.append(size)
            if let error = airttyPopFirst(&resizeErrors) { throw error }
            return true
        }
    }
        calls.append(.claimControl(sessionID, expectedGeneration, size))
        return true
    }

    @discardableResult
    public func resize(_ size: TerminalSize, token: TerminalWriteToken) -> Bool {
        guard !finished, token.isCurrent() else { return false }
        if let handleID, let tokenHandleID = token.handleID, handleID != tokenHandleID { return false }
        if replayLeg != token.replayLeg { return false }
        if let requiredEpoch = token.requiredControllerArbitrationEpoch {
            guard currentRole == .controller, arbitrationEpoch == requiredEpoch else { return false }
        }
        calls.append(.resize(size))
        return true
    }
    public func reconnectNow() { calls.append(.reconnectNow) }

    public func detach() async {
        calls.append(.detach)
        if !finished {
            if let events = detachEvents {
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
        case .resize(let requiredControllerEpoch):
            guard !stamp.inReplay, !current.inReplay, stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch,
                  stamp.replayLeg == current.replayLeg else { return .notAttached }
            if let requiredControllerEpoch {
                guard role == .controller, arbitrationEpoch == requiredControllerEpoch else { return .notWritable }
            }
        }
        guard stamp.generationEpoch == current.generationEpoch,
              stamp.writableGeneration == current.writableGeneration,
              let generation = current.writableGeneration else { return .staleGeneration }
        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
        return nil
205:                parsed: state.parsed.stamp,
206:                parsedRole: state.parsed.role,
207:                parsedArbitrationEpoch: state.parsed.arbitrationEpoch,
237:            let previousParsed = state.parsed.stamp
238:            let previousParsedRole = state.parsed.role
239:            let previousParsedArbitration = state.parsed.arbitrationEpoch
244:            let parsedControlChanged = previousParsedRole != state.parsed.role
245:                || previousParsedArbitration != state.parsed.arbitrationEpoch
246:            let notify = (previous != state.snapshot() || previousParsed != state.parsed.stamp || parsedControlChanged || terminatedNow)
333:    var parsedStamp: WriteAdmissionStamp { lock.withLock { $0.parsed.stamp } }
335:    func captureParsed(_ kind: WriteAdmission.Kind) -> WriteAdmission? {
347:    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
349:            state.parsed.advance(event)
354:    func controlAdmission(requireParsed: Bool = true) -> TerminalControlAdmission? {

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export PATH=/Applications/Xcode.app/Contents/Developer/usr/bin:$PATH; git --no-optional-locks status --short | shasum; cd Packages/SSHMonKit/Sources/SSHMonCore;  sed -n '"'354,370p' Terminal/TerminalSessionTransportWriter.swift; sed -n '140,150p;208,216p' Terminal/TerminalSessionEventHandler.swift; rg -n 'enqueueCount' | head; sed -n '344,354p' Terminal/TerminalSessionInputGate.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
24517a4ae82747014289e10f8cb698f8bb63fad7  -
    private func reevaluatePending() {
        writes.purge()
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            let admissionState = inputGate.resizeAdmissionState()
            let ready = state.resolve(using: admissionState) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
    }

    func closeWithoutStart() {
        closeQueues()
    }

    func finish() {
        closeQueues()
    }

    func handleBarrierEvent(_ event: AirTTYTerminalEvent) {
        guard !isEnded else { return }
        guard checkpointController.scope.isLive else { handleStreamEOF(); return }
        defer { if !isEnded { syncDurableControlLease() } }
        inputGate.observeParsedEvent(event)

        switch event {
        case .output(let segment):
            handleSegmentBatchAsync([segment], completion: {})

                state.link = .attached(updated)
                scheduleCoalescedPublish()
            }

        case .controlChanged(let control):
            handleControlChangedEvent(control)

        case .controlDenied(let reason, let kind):
            recordInputNotice(.denied(reason: reason))
Connection/AirTTYStreamBuffer.swift:56:        var enqueueCount = 0; var dequeueCount = 0; var capacityWaitCount = 0
Connection/AirTTYStreamBuffer.swift:87:                enqueueCount: enqueueCount, dequeueCount: dequeueCount, capacityWaitCount: capacityWaitCount,
Connection/AirTTYStreamBuffer.swift:135:                    enqueueCount += 1; dequeueCount += 1; updatePeaks()
Connection/AirTTYStreamBuffer.swift:143:                    enqueueCount += 1; updatePeaks(); actions.add(hooks?.onEnqueue, metrics())
Connection/AirTTYStreamBuffer.swift:166:                reservedBytes -= item.cost; enqueueCount += 1; dequeueCount += 1; updatePeaks()
Connection/AirTTYStreamFrame.swift:60:    let enqueueCount: Int
        }
    }

    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
        update { state in
            state.parsed.advance(event)
            if case .ended = event { state.isEnded = true }
        }
    }

    func controlAdmission(requireParsed: Bool = true) -> TerminalControlAdmission? {

hook: PostToolUse
hook: PostToolUse Completed
codex
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 0 | P2: 1

## Round 4 P1 re-verification

**PASS.** Controller ownership now survives admission through final wire submission.

- `TerminalSessionTransportWriter.swift:172–205` binds controller resizes to their arbitration epoch.
- `TerminalSessionAdmissionTypes.swift:109–115` rejects stale controller admissions.
- `AirTTYTerminalAttachment+Input.swift:138–150` and `AirTTYPTYActivity.swift:459–477` revalidate ownership after `onBeforeWireWrite`.
- Both fake transports enforce the controller epoch.
- The 6A and 6B regressions cover shared-mode demotion and ABA invalidation.

## Remaining P2

**Promotion can schedule duplicate resize submissions.**

`TerminalSessionEventHandler.swift:145,213` advances parsed admission before processing the promotion. This can wake the resize consumer through `TerminalSessionInputGate.swift:244–253` and `TerminalSessionTransportWriter.swift:354–362`.

A possible ordering is:

1. The consumer admits an unsubmitted controller layout before the forced obligation exists.
2. `TerminalSessionEventHandler+Size.swift:65` creates the forced obligation.
3. The first submission succeeds with `obligationID == nil`, leaving the new obligation outstanding.
4. The consumer submits the same layout again.

The host's idempotent size commit limits the impact. However, the single-submission guarantee is not structurally enforced, and the new ABA test's hook-count assertion can become scheduling-dependent.

The writer should recognize a successful in-flight submission satisfying the same controller identity and layout obligation.

## Repository checks

| Check | Result |
|---|---|
| Protected TERM-size-A files modified | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files ≤ 500 lines | **116/116** |
| Non-upstream maximum | 500 lines |
| Excluded upstream `Terminal.swift` | 7,519 lines |
| Files modified during review | **0** |

Initial and final Git status fingerprints matched. This was read-only source and regression-test inspection. No builds or tests were executed.

**Final disposition:** The Round 4 P1 is closed. One P2 remains concerning duplicate promotion synchronization.
hook: Stop
hook: Stop Completed
tokens used
38,575
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 0 | P2: 1

## Round 4 P1 re-verification

**PASS.** Controller ownership now survives admission through final wire submission.

- `TerminalSessionTransportWriter.swift:172–205` binds controller resizes to their arbitration epoch.
- `TerminalSessionAdmissionTypes.swift:109–115` rejects stale controller admissions.
- `AirTTYTerminalAttachment+Input.swift:138–150` and `AirTTYPTYActivity.swift:459–477` revalidate ownership after `onBeforeWireWrite`.
- Both fake transports enforce the controller epoch.
- The 6A and 6B regressions cover shared-mode demotion and ABA invalidation.

## Remaining P2

**Promotion can schedule duplicate resize submissions.**

`TerminalSessionEventHandler.swift:145,213` advances parsed admission before processing the promotion. This can wake the resize consumer through `TerminalSessionInputGate.swift:244–253` and `TerminalSessionTransportWriter.swift:354–362`.

A possible ordering is:

1. The consumer admits an unsubmitted controller layout before the forced obligation exists.
2. `TerminalSessionEventHandler+Size.swift:65` creates the forced obligation.
3. The first submission succeeds with `obligationID == nil`, leaving the new obligation outstanding.
4. The consumer submits the same layout again.

The host's idempotent size commit limits the impact. However, the single-submission guarantee is not structurally enforced, and the new ABA test's hook-count assertion can become scheduling-dependent.

The writer should recognize a successful in-flight submission satisfying the same controller identity and layout obligation.

## Repository checks

| Check | Result |
|---|---|
| Protected TERM-size-A files modified | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files ≤ 500 lines | **116/116** |
| Non-upstream maximum | 500 lines |
| Excluded upstream `Terminal.swift` | 7,519 lines |
| Files modified during review | **0** |

Initial and final Git status fingerprints matched. This was read-only source and regression-test inspection. No builds or tests were executed.

**Final disposition:** The Round 4 P1 is closed. One P2 remains concerning duplicate promotion synchronization.
