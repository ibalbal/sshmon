Reading prompt from stdin...
WARNING: This thread is configured to ask a human for approval. `codex exec` runs non-interactively and immediately rejects approval requests it receives.
- To review requests yourself, run this turn from the TUI.
- To change the thread's saved reviewer, pass `--config 'approvals_reviewer="auto_review"'` to `codex exec resume`.
- To disable approval prompts for this and future turns, pass `--config 'approval_policy="never"'` to `codex exec resume`.
OpenAI Codex v0.177.1
--------
workdir: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
model: gpt-6.3-astra
provider: openai
approval: on-request
sandbox: read-only
reasoning effort: low
reasoning summaries: none
session id: 01a2ae1b-6732-7c72-a4e5-f4aa91710834
--------
user
You are performing a strict, read-only adversarial code review (Round 4 — final verification) of **TERM-size-C** in the current working tree (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710`, HEAD `ddd0b664`, uncommitted TERM-size-C changes).

Do NOT modify any files. Only read files and run read-only git/grep/wc commands.

### Authoritative context
1. Read `docs/refactor/dispatch/TERM-size-C-review3-codex.last.md` (Round 3 verdict: `REQUEST_CHANGES`, `P0: 0 | P1: 2 | P2: 1`).
2. Authoritative spec: `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, `.agents/skills/apple-design/SKILL.md`, and Coordinator #44 approval (covering `TerminalRenderSurfaceMailbox.swift` `.simulator` snapshot publish parity + expanded C file list).

### Round 3 fixes to verify rigorously (try to break them with counterexamples!)
1. **R3 P1 #1 (Cross-layout reveal vertical origin + DECDWL double-width)**:
   - Inspect `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift` (`panOffsetToRevealLogicalInsertionPoint`):
     - Removed `sameMetrics` stale `rowOriginYPixels` reuse.
     - Always constructs a fresh `TerminalPresentedLineTransform.make(viewportRow: anchorRow, renderMode: snapshot.line(forViewportRow: anchorRow)?.lineTransform.renderMode ?? .single, layout: currentLayout, clipRect: effectiveClip)` and calls `.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: currentLayout)`.
   - Inspect regression tests in `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift` (`testCrossLayoutHeightShrinkDECDWLFontChangeAndLogicalAnchorMovement`): height-only shrink (`600pt -> 300pt`, identical `cellMetrics` and `contentInsets`), DECDWL `.doubleWidth` line across font metric increase (`8x16 -> 12x22`), and `hasLogicalInsertionAnchorMoved`.
2. **R3 P1 #2 (Cursor visibility changes prematurely consuming pending reveal)**:
   - Inspect `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift` (`hasLogicalInsertionAnchorMoved(from:to:)`) and `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift` (`handlePresentedSnapshotDidUpdate`):
     - Logical anchor movement compares ONLY `(col, bufferRow, viewportRow, isPendingWrap)`, ignoring `isCursorVisible`.
     - Verify the exact R3 counterexample (`key input at col 10 -> CSI ?25l hide -> present -> CSI 30;150H + CSI ?25h move/show -> present`) preserves `pendingRevealAfterInput` across the intermediate hide frame and reveals `(30, 150)` on the final frame.
   - Inspect the deterministic UI regression in `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift` (Step 6).
3. **R3 P2 #3 (Exactly-once gated multiline paste reveal verification)**:
   - Inspect `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift` (Step 9) and `App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift` (`FakeHostView.RevealTracker` `@Observable` backing `revealInsertionPointCount`).
   - Verify exact `revealInsertionPointCount` assertions across initial (`0`) -> unconfirmed (`0`) -> suspended (`0`) -> rejected (`0`) -> second suspended (`0`) -> `.written` (`1`, remaining `1` after 2 display ticks).
4. **Full diff sanity & hygiene spot-check**:
   - Confirm zero new regressions, zero edits to forbidden directories (`mesh/`, `Packages/SSHMonKit/`, `App/macOS/`, `Packages/SwiftTerm/Sources/SwiftTerm/Mac/`), only `TerminalRenderSurfaceMailbox.swift` under `Apple/`, all 30 modified/new Swift files `<= 500` lines, zero `Task.yield()` / `Task.sleep` / `try?` / empty `catch`, zero unwired hooks, and no patches or duplicate state introduced.

### Output format
- Start with `**Verdict: APPROVE**` or `**Verdict: REQUEST_CHANGES**` and `**P0: X | P1: Y | P2: Z**`.
- Include a Round 3 closure matrix (R3 P1 #1, R3 P1 #2, R3 P2 #3), any new findings with exact `file:line` and concrete counterexamples (if any), and concise hygiene confirmation.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll check the Round 3 counterexamples against the current code and tests, then audit the diff using only read-only commands.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; test -d .codegraph && echo indexed; grep '"'^#'"' docs/refactor/PLAN.md; head -12 docs/refactor/TASKS.md; cat docs/refactor/dispatch/TERM-size-C-review3-codex.last.md; git rev-parse --short HEAD; git status --short" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 4320ms:
# AirTTY（原 SSH Mon）分层重构方案：连接 → 终端 → Agent CLI → Bots/编排 → 页面
## 0. 背景（为什么重构）
### 已锁定决策（用户确认）
## 0.1 分层与职责边界（全项目审阅后补，用户 2026-12-12 同意）
## 1. 执行总则（所有阶段适用）
## 2. 审查门（Claude 负责）
## 3. 执行分工与协作流程
## 4. 功能总表（用户视角，每阶段验收以此为准）
## 5. 页面与操作设计规范（第 4、5 阶段强制执行，第 2 阶段终端视觉同样适用）
### 5.1 依据与工具
### 5.2 「灵魂」：AirTTY 的设计主张（每个页面都要体现）
### 5.3 页面产出流程（每个页面/主要流程）
### 5.4 信息架构定稿（第 4 阶段页面依此实现，第 5 阶段打磨）
## 阶段 0 · 冻结与基线（约 2–3 天）
## 阶段 1 · 连接层：内网 / 外网 / Mesh / 绕过 TUN（约 3–4 周）
### 目标架构
### 1.1 唯一路由模型（先提交，过接口审查）
### 1.2 统一规划与拨号（`mesh/conn`）
### 1.3 TUN 绕过（只改结构，不改原则）
### 1.4 信任、认证、生命周期各收敛为一份
### 1.5 Swift 侧收敛
### 验证
## 阶段 2 · 终端层：会话、渲染、滚动（约 3–4 周）
### 目标架构
### 2.1 会话统一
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
**Verdict: REQUEST_CHANGES**

**P0: 0 | P1: 2 | P2: 1**

Reviewed HEAD `ddd0b664`, the working-tree diff, all seven new Swift files, Round 2 findings, §三, repository rules and Apple Design guidance. Coordinator approval #44 is accepted. No files modified.

## P1 — Remaining functional defects

### 1. Cross-layout reveal still reuses stale vertical geometry

**Locations**
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:275–284`
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift:265–267,393–394,417–420,437–445`

The width-shrink and font-increase fixes are valid. However, `sameMetrics` compares only cell metrics and content insets. When those match, reveal reuses the presented line's `rowOriginYPixels`, which was calculated using the previous drawable height.

**Counterexample:** The keyboard reduces viewport height from 600 pt to 300 pt before presentation, with unchanged font metrics and insets. The old bottom-origin pixel coordinate is converted using the new drawable height, shifting the calculated cursor position upward by 300 unscaled points. Immediate reveal can consequently leave an offscreen cursor hidden.

The font-change fallback also discards the presented line's DEC double-width render mode.

**Required fix:** Construct the logical line transform from the current layout and the snapshot's logical render mode. Add height-shrink and double-width font-change regression tests.

### 2. Cursor visibility changes prematurely consume pending reveal

**Locations**
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:181–195`
- `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalRenderFrameTypes.swift:167–177`
- `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalRenderSource.swift:262–271`

`anchorMoved` compares the entire `TerminalInputAnchor`. Its synthesized equality includes `isCursorVisible`.

A normal TUI redraw can therefore produce this sequence:

1. Key input arms reveal at visible column 10.
2. The application hides its cursor without changing coordinates.
3. That intermediate frame presents. `anchorMoved` becomes true and clears pending reveal.
4. The application moves the cursor to column 150 and shows it.
5. The final frame presents without revealing the new position.

This is a user-visible failure despite the existing single-frame cursor-movement test passing.

**Required fix:** Determine logical insertion-point movement using position and pending-wrap semantics. Preserve pending reveal across visibility-only presentations. Add a deterministic hide → present → move/show → present regression case.

## P2 — Verification gap

### 3. Gated paste test does not establish exactly-once reveal

**Locations**
- `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift:218–251`
- `App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift:141–143`

The gated transport successfully exercises suspended, rejected and successful delivery. The success assertion checks only `panOffset.x > 100`.

Because reveal is idempotent, duplicate reveal calls produce the same final position. The existing `revealInsertionPointCount` spy is never asserted.

Add explicit call-count assertions for unconfirmed, suspended, rejected and successful delivery, expecting `0 → 0 → 0 → 1`.

The production multiline-paste ownership fix itself is structurally correct.

## Round 2 closure matrix

| R2 item | Result | Assessment |
|---|---|---|
| P1 #1 — Confirmed paste | **Closed** | Core callback exclusively resets subrow offset. Confirmed reveal occurs only after `.written`. |
| P1 #2 — Single-line paste | **Closed** | Direct writable reveal is independent of alternate-screen and scrollback-follow policy. |
| P1 #3 — Cross-layout reveal | **Partial** | Width shrink and font increase addressed. Stale vertical origin and visibility-only anchor transitions remain. |
| P1 #4 — Alternate-screen residual | **Closed** | Scroll-generated arrows use `revealCursor: false`, preserving horizontal browsing. |
| P2 #5 — Deterministic coverage | **Partial** | All eight requested scenarios are represented. Exactly-once paste delivery remains unverified. |
| P2 #6 — Whitelist | **Closed** | Coordinator approval #44 covers the expanded scope. |

Keyboard, IME and reset routing are present. Manual canvas pan, two-finger pan, pinch and `resetViewportZoom()` clear pending reveal.

## Deterministic test audit

| Acceptance case | Result |
|---|---|
| Mounted zero-rebound, both ending orders, −600 pt/s | Covered |
| Mounted production `TabView(.page)` and ancestor failure requirement | Covered |
| Cmd− floor following awaited configuration | Covered |
| Post-presentation cursor movement | Covered for single-frame movement |
| 780 → 390 pt shrink and increased font metrics | Covered |
| Suspended/rejected/written paste and alternate-screen single-line paste | Partial — call count missing |
| Writable TUI SGR press, drag and release | Covered |
| Alternate-screen partial vertical consumption and residual arrow | Covered |

## Hygiene and lock audit

| Check | Result |
|---|---|
| Mailbox observer invocation outside `storage.withLock` | **PASS** — `TerminalRenderSurfaceMailbox.swift:262–268` |
| Simulator-only eligible snapshot publication | **PASS** |
| Forbidden directory modifications | **PASS** — none |
| All 30 modified/new Swift files ≤500 lines | **PASS** — maximum 496 |
| `Task.yield()` / `Task.sleep` in reviewed tests | **PASS** — zero |
| `try?` / empty `catch` in reviewed files | **PASS** — zero |
| Unwired hooks | **PASS** — 151 scanned, 139 wired, 12 allowlisted |

The hooks scanner passed independently through its unchanged Python body. The recorded log under `.build/test-all/20261226-003422-61265/logs/` also reports PASS. I did not rerun builds or simulator tests during this read-only review.

**Approval condition:** Resolve the two cursor-reveal defects and establish exactly-once paste verification. The remaining Round 2 ownership, residual-scroll, scope and mailbox fixes can stand.git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-lRzZJRfA' (errno=Operation not permitted)
2026-12-26 00:49:31.246 xcodebuild[86664:119619385]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:49:31.460 xcodebuild[86664:119619380] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-9GNhkGV8' (errno=Operation not permitted)
2026-12-26 00:49:32.066 xcodebuild[86670:119619441]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:49:32.193 xcodebuild[86670:119619439] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
ddd0b664
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-TT4JiFWm' (errno=Operation not permitted)
2026-12-26 00:49:33.345 xcodebuild[86680:119619602]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:49:33.468 xcodebuild[86680:119619583] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-rfLm55OY' (errno=Operation not permitted)
2026-12-26 00:49:34.121 xcodebuild[86690:119619675]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:49:34.250 xcodebuild[86690:119619657] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
 M App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
 M App/iOS/MobileTerminalSessionController.swift
 M App/iOS/Terminal/MobileFullScreenTerminalView.swift
 M App/iOS/Terminal/MobileTerminalSessionContracts.swift
 M App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift
 M App/iOS/Terminal/TerminalSessionPage.swift
 M App/iOS/Terminal/TerminalSessionStateControls.swift
 M App/iOS/Terminal/TerminalSessionStatePresentation.swift
 M App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift
 M App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift
 M App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
 M App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
 M App/iOS/Testing/MobileTerminalSessionControllerTests.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+Accessibility.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ScrollPhysics.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
 M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
 M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
?? .agents/skills/emil-animation-vocabulary/
?? .agents/skills/emil-apple-design/
?? .agents/skills/emil-break-ui/
?? .agents/skills/emil-choreograph/
?? .agents/skills/emil-gestures/
?? .agents/skills/emil-interrupt-ui/
?? .agents/skills/emil-remove-animations/
?? .agents/skills/emil-review-animations/
?? .agents/skills/emil-write-swift/
?? App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift
?? App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift
?? App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
?? App/iOS/Testing/MobileTerminalViewportScalingTests.swift
?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift
?? Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift
?? docs/refactor/cards/TERM-size-contract.md
?? docs/refactor/dispatch/TERM-observer-size-card-codex.last.md
?? docs/refactor/dispatch/TERM-observer-size-card-codex.md
?? docs/refactor/dispatch/TERM-size-A-card-codex.last.md
?? docs/refactor/dispatch/TERM-size-A-card-codex.md
?? docs/refactor/dispatch/TERM-size-C-review1-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review1-codex.md
?? docs/refactor/dispatch/TERM-size-C-review2-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review2-codex.md
?? docs/refactor/dispatch/TERM-size-C-review3-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review3-codex.md
?? docs/refactor/dispatch/TERM-size-C-review4-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review4-codex.md

hook: PostToolUse
hook: PostToolUse Completed
codex
I confirmed HEAD `ddd0b664`. I’ll use the Apple Design skill for the interaction review and check the reveal logic against the approved scope.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; grep -A45 '"'^## 三'"' /tmp/airtty-term-size-bc-final-specs.md; grep '"'^#'"' AGENTS.md docs/refactor/cards/AGY-CODE-RULES.md .agents/skills/apple-design/SKILL.md | head -65; grep -n '' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift | head -225; grep -n '' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift | tail -125" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
## 三、任务卡 TERM-size-C：iOS 桥接 + MobileTerminalView 缩放/平移/手势/横幅

### C.1 文件白名单（含全部 6 个 iOS 协议实现者 + 真实分页所有者）

**SwiftTerm iOS 视图层（`Packages/SwiftTerm/Sources/SwiftTerm/iOS/`）**
1. `MobileTerminalHostContracts.swift` — 暴露 `viewportTransform`、`minReadableFontPointSize`（默认 `9.0`）、`manualViewportScale: CGFloat?`、`resetViewportZoom()`、`hostView(_:didChangeViewportTransform:)` 及 `isWritable` 交互上下文。
2. `MobileTerminalView.swift` — 透传 `minViewportScale`、`manualViewportScale`、`panOffset`；上报 `localViewportCapacity` 意图；切会话或网格回落视口内自动 clamp/归零。
3. `MobileTerminalView+ScrollPhysics.swift` — 2D 画布平移物理与阻尼/惯性（`isReduceMotionEnabled` 禁用惯性），暴露 `shouldAllowOuterHorizontalPaging(translationX:velocityX:) -> Bool`。
4. `MobileTerminalView+SelectionAndSearch.swift` — `.tuiMouseDrag` 与远端滚轮严格要求 `interactionContext.isWritable`（只读旁观者永走本地 1 指平移）；新增双指平移 `twoFingerPanGesture`（`min=2, max=2`，中止惯性不触发分页，`|pinch.scale - 1| > 0.08` 让位给捏合）；远端超视口/只读模式下捏合独占调节 `manualViewportScale`（`[5.0 / fontPt, 1.0]`，零重排、零远端 resize），锚点验收语义为「合法区间 `[0, maxPan]` 保持不动点、越界夹持最近合法 pan、完全适配归零左上对齐、取消恢复起始比例与 pan」；网格与本地匹配且可写无手动比例时沿用既有 `temporaryFontSizeOffset` 捏合；长按选区近边缘 auto-pan。
5. `MobileTerminalView+SearchAndText.swift` — 泪滴手柄高度与对齐改用已缩放 `startRect.height`/`endRect.height`（删未缩放 `cellMetrics.heightPoints`），保持 `>= 44×44 pt` 热区。
6. `MobileTerminalView+TextInput.swift` — `caretRect`/`firstRect`/`selectionRects` 用视图空间矩形，输入/移动光标时 `ensureInsertionPointVisible`。
7. `MobileTerminalView+Accessibility.swift` — VoiceOver 帧用视图空间 `accessibilityLineFrame`。

**iOS App 桥接、分页与横幅层（`App/iOS/`）**
8. `App/iOS/Terminal/MobileFullScreenTerminalView.swift` — 真实 `TabView(.page)` 所有者：未贴边水平平移或双指平移时阻止外层分页抢占，贴边后平滑放行。
9. `App/iOS/Terminal/MobileTerminalSessionContracts.swift` — 增加 `remoteGridSize`、`localViewportCapacity`、`isManualViewportScaleActive`。
10. `App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift` — 透传 `core.state.gridSize`，转发 `localViewportCapacity` 意图，分流显示比例捏合与常规字号捏合，实现 `didChangeViewportTransform`。
11. `App/iOS/{MobileTerminalSessionController,MobileTerminalSessionController+BridgeAndPreview}.swift` — 透传 `gridSize`、控制者名、`isWritable`、`resetViewportZoom()`。
12. `App/iOS/Terminal/{TerminalSessionStatePresentation,TerminalSessionStateControls,TerminalSessionPage}.swift` — 不一致横幅展示宿主尺寸 + 控制者名 + 已接通「接管控制」；手动缩放覆盖时展示已接通「适应屏幕」（调 `resetViewportZoom()`，零假按钮）。

**iOS 测试白名单（C，含全部 SwiftTerm & App 协议替身）**
13. `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift` — 迁移 `FakeMobileTerminalHostView` & `SpyMobileTerminalHostEventReceiver` 并验证 `didChangeViewportTransform`。
14. `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift` — 迁移 `SpyHostEventReceiver`。
15. `App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift` — 串行接续 B：扩展 `FakeHostView`。
16. `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`（新增）
17. `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`（新增）

### C.2 确定性验收测试矩阵
1. `160×48` 在 `390pt` 宽 iPhone 按 `9pt` 下限缩放并开启水平/垂直平移；`40×12` 小网格 1:1 左上角对齐且 `canPan == false`。
2. `manualViewportScale < autoFitScale` 概览缩放、合法区间锚点不变性、越界 clamp、完全适配归零、手势取消完整回滚、且全过程零远端 `resize`。
3. 只读旁观者 + TUI 鼠标模式 1 指走本地 `.viewportPan`（零远端鼠标写入）；可写 TUI 鼠标模式 1 指走 `.tuiMouseDrag`、双指走 `.viewportPan`（取消惯性）、捏合 `|scale - 1| > 0.08` 让位；未贴边不触发 `MobileFullScreenTerminalView` 分页、贴边放行。
4. 0.5x 缩放+平移下泪滴手柄高度匹配 `startRect.height`/`endRect.height` 且命中热区 `>= 44×44 pt`；`caretRect`/`firstRect`/`hitTest` 误差 `<= 1 pt`；输入时 `ensureInsertionPointVisible`。
5. 横幅文案正确，「接管控制」与「适应屏幕」均 100% 接通，`scripts/check-unwired-hooks.sh` PASS。

---

## 四、待 Coordinator / 用户确认的产品决策项（不阻塞架构冻结）

1. **可读最小字号下限**：Mac 默认 `8.0 pt`、iOS 自动适配默认 `9.0 pt`（iOS 手动捏合缩小下限 `5.0 pt`）。是否认可该默认值？
2. **可写 TUI 鼠标模式本地平移手势**：Mac 采用「水平滚动 + `Option + 滚轮`」，iOS 采用「专用双指平移（`|pinchScale - 1| > 0.08` 让位给捏合）」，只读旁观者永远走本地滚动/平移。是否认可？
3. **尺寸不一致横幅文案**：旁观者显示 `"远端尺寸 94×37（由 <设备名> 控制）"` + 既有「接管控制」；可写受限时显示 `"实际尺寸 94×37"`；iOS 手动捏合覆盖时额外显示「适应屏幕」。是否认可？
4. **第 20 份黄金契约文件与 `WIRE.md` 归属**：确认 `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`（及 `ConnectionContractRegistry.swift` 登记）和 `mesh/conn/WIRE.md` 是在 A+B 联调前由 Claude 接口提交补齐，还是放入 B 的白名单统一提交？
AGENTS.md:# AirTTY 重构期 · AI 执行代理规则
AGENTS.md:## 角色与目录归属
AGENTS.md:## 必须遵守
AGENTS.md:## 设计与审查纪律（Claude 必读，派发设计/审查的代理同样适用）
AGENTS.md:## 测试命令
AGENTS.md:# 全量门禁（验收以此为准）：标准检查、Go vet/test/-race、SSHMonKit 与 SwiftTerm、
AGENTS.md:# 从源码构建 netd 夹具、macOS App 测试、iOS 构建、必跑真实进程用例
AGENTS.md:## 页面与交互设计（agy 必读，Codex 涉及 CLI 输出文案时也适用）
AGENTS.md:## 并行执行（提高效率）
docs/refactor/cards/AGY-CODE-RULES.md:# agy 代码要求（每次派发必读）
docs/refactor/cards/AGY-CODE-RULES.md:## 0. 欢迎更好的做法
docs/refactor/cards/AGY-CODE-RULES.md:## 1. 先找所有者，再写代码
docs/refactor/cards/AGY-CODE-RULES.md:## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
docs/refactor/cards/AGY-CODE-RULES.md:## 3. 必须做到
docs/refactor/cards/AGY-CODE-RULES.md:## 4. 报告必须包含
docs/refactor/cards/AGY-CODE-RULES.md:## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
docs/refactor/cards/AGY-CODE-RULES.md:## 不得擅自上传或下载大文件（用户 2026-12-22）
docs/refactor/cards/AGY-CODE-RULES.md:## 数据隔离（2026-12-24 起，硬性）
.agents/skills/apple-design/SKILL.md:# Apple Design Skill
.agents/skills/apple-design/SKILL.md:## The references
.agents/skills/apple-design/SKILL.md:### Always load
.agents/skills/apple-design/SKILL.md:### Load by what is on screen
.agents/skills/apple-design/SKILL.md:### Every page, by Apple's section
.agents/skills/apple-design/SKILL.md:## Apple's design principles
.agents/skills/apple-design/SKILL.md:## Review process
.agents/skills/apple-design/SKILL.md:### Step 1: Establish context
.agents/skills/apple-design/SKILL.md:### Step 2: Load references
.agents/skills/apple-design/SKILL.md:### Step 3: Audit through five lenses, in this order
.agents/skills/apple-design/SKILL.md:#### Lens 1: Accessibility (failures are Critical)
.agents/skills/apple-design/SKILL.md:#### Lens 2: Platform conventions (failures are usually High)
.agents/skills/apple-design/SKILL.md:#### Lens 3: Visual design and craft (findings are High or Medium)
.agents/skills/apple-design/SKILL.md:#### Lens 4: Interaction (findings are usually Medium)
.agents/skills/apple-design/SKILL.md:#### Lens 5: Content and writing (findings are usually Medium)
.agents/skills/apple-design/SKILL.md:### Step 4: Write the report
.agents/skills/apple-design/SKILL.md:## Design review: <name>
.agents/skills/apple-design/SKILL.md:### Summary
.agents/skills/apple-design/SKILL.md:### Critical
.agents/skills/apple-design/SKILL.md:### Improvements
.agents/skills/apple-design/SKILL.md:### Craft notes
.agents/skills/apple-design/SKILL.md:### What works
.agents/skills/apple-design/SKILL.md:### Platform notes
.agents/skills/apple-design/SKILL.md:## Specialized review modes
.agents/skills/apple-design/SKILL.md:## Design improvement mode
.agents/skills/apple-design/SKILL.md:## Working rules
1:#if os(iOS) || os(visionOS)
2:import CoreGraphics
3:import Foundation
4:import UIKit
5:
6:// MARK: - iOS Viewport Transform, Multitouch Arbitration & Coherent Cursor Reveal
7:
8:extension MobileTerminalView {
9:    /// True strictly when remote mouse reporting is enabled AND this session is writable
10:    /// (read-only observers and history archives always keep touch drags local).
11:    public var isRemoteMouseReportingActive: Bool {
12:        interactionContext.isMouseReportingEnabled
13:            && interactionContext.isWritable
14:            && !interactionContext.isHistoryOnly
15:    }
16:
17:    public var minReadableFontPointSize: Double {
18:        get { _minReadableFontPointSize }
19:        set {
20:            let clamped = max(
21:                1.0,
22:                newValue.isFinite ? newValue : MobileTerminalViewportGeometry.defaultMinReadableFontPointSize
23:            )
24:            guard abs(_minReadableFontPointSize - clamped) > 1e-4 else { return }
25:            _minReadableFontPointSize = clamped
26:            notifyViewportTransformIfNeeded()
27:        }
28:    }
29:
30:    public var manualViewportScale: Double? {
31:        lastAppliedTransform.manualViewportScale
32:    }
33:
34:    /// Live uniform scale and 2D pan transform derived strictly from one coherent geometry
35:    /// generation (`lastAppliedLayout` + `lastAppliedTransform` + authoritative grid dimensions),
36:    /// never mixing a stale `presentedSnapshot` cell metric with a newer applied transform.
37:    public var viewportTransform: TerminalViewportTransform {
38:        let coherentLayout = lastAppliedLayout ?? presentedSnapshot?.layout
39:        let scale = max(1.0, coherentLayout?.scale ?? visibilityState.scale)
40:        let drawable: TerminalPixelSize = {
41:            if !lastAppliedTransform.drawableSize.isEmpty { return lastAppliedTransform.drawableSize }
42:            if let coherentLayout, !coherentLayout.drawableSize.isEmpty { return coherentLayout.drawableSize }
43:            return visibilityState.drawableSize
44:        }()
45:        guard !drawable.isEmpty else { return .identity }
46:
47:        let metrics = coherentLayout?.cellMetrics ?? lastComputedCellMetrics
48:        let gridCols = max(1, interactionContext.authoritativeColumns ?? coherentLayout?.columns ?? 1)
49:        let gridRows = max(1, interactionContext.authoritativeRows ?? coherentLayout?.rows ?? 1)
50:        let insets = lastAppliedTransform.contentInsets
51:        let boundsRect = TerminalRect(
52:            x: 0,
53:            y: 0,
54:            width: Double(drawable.width) / scale,
55:            height: Double(drawable.height) / scale
56:        )
57:        let minScale = lastAppliedTransform.minViewportScale > 0
58:            ? lastAppliedTransform.minViewportScale
59:            : MobileTerminalViewportGeometry.minViewportScale(
60:                forFontPointSize: lastAppliedFontPointSize,
61:                minReadableFontPointSize: _minReadableFontPointSize
62:            )
63:        let normalizedManual = MobileTerminalViewportGeometry.normalizeManualViewportScale(
64:            lastAppliedTransform.manualViewportScale,
65:            fontPointSize: lastAppliedFontPointSize
66:        )
67:        return TerminalViewportTransform.compute(
68:            gridCols: gridCols,
69:            gridRows: gridRows,
70:            cellWidthPoints: metrics.widthPoints,
71:            cellHeightPoints: metrics.heightPoints,
72:            viewportBoundsPoints: boundsRect,
73:            contentInsets: insets,
74:            minViewportScale: minScale,
75:            manualViewportScale: normalizedManual,
76:            requestedPanOffset: lastAppliedTransform.panOffset
77:        )
78:    }
79:
80:    var shouldUseViewportScalePinch: Bool {
81:        guard !interactionContext.isHistoryOnly else { return false }
82:        let tf = viewportTransform
83:        return tf.isScaled || tf.canPan || manualViewportScale != nil || !interactionContext.isWritable
84:    }
85:
86:    public func resetViewportZoom() {
87:        stopKineticScroll()
88:        clearPendingRevealAfterInput()
89:        eventReceiver?.hostViewDidRequestResetViewportZoom(self)
90:        notifyViewportTransformIfNeeded()
91:    }
92:
93:    public func revealInsertionPointAfterAcceptedInput() {
94:        requestInsertionPointRevealForUserInput()
95:    }
96:
97:    public func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
98:        MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(
99:            transform: viewportTransform,
100:            isTwoFingerPanning: isTwoFingerViewportPanActive,
101:            translationX: translationX,
102:            velocityX: velocityX
103:        )
104:    }
105:
106:    /// Accumulates an incremental 2D viewport pan delta in view points, clamps to `[0, maxPanOffset]`,
107:    /// routes the target pan offset to the single presentation owner (`eventReceiver`), and returns
108:    /// the actually consumed `(dx, dy)` in pan-offset points.
109:    @discardableResult
110:    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
111:        let tf = viewportTransform
112:        let current = tf.panOffset
113:        let safeDX = deltaX.isFinite ? deltaX : 0.0
114:        let safeDY = deltaY.isFinite ? deltaY : 0.0
115:
116:        let targetX = tf.canPanHorizontally
117:            ? min(tf.maxPanOffset.x, max(0.0, current.x + safeDX))
118:            : current.x
119:        let targetY = tf.canPanVertically
120:            ? min(tf.maxPanOffset.y, max(0.0, current.y + safeDY))
121:            : current.y
122:
123:        let consumed = TerminalPoint(x: targetX - current.x, y: targetY - current.y)
124:        guard abs(consumed.x) > 1e-4 || abs(consumed.y) > 1e-4 else { return .zero }
125:
126:        let target = TerminalPoint(x: targetX, y: targetY)
127:        if let receiver = eventReceiver {
128:            receiver.hostView(self, didRequestViewportPan: target)
129:        } else {
130:            lastAppliedTransform.panOffset = target
131:        }
132:        notifyViewportTransformIfNeeded()
133:        layoutSelectionHandles()
134:        return consumed
135:    }
136:
137:    /// Reveals the logical cursor immediately (coherent & idempotent across repeated calls, viewport
138:    /// shrinks, and font changes before the next Metal draw) and arms post-presentation reveal.
139:    func requestInsertionPointRevealForUserInput(expectsRemoteCursorMove: Bool = true) {
140:        guard interactionContext.isWritable, !interactionContext.isHistoryOnly else { return }
141:        revealBaselineAnchor = presentedSnapshot?.inputAnchor
142:        revealBaselineSceneRevision = presentedSnapshot?.sceneRevision
143:        pendingRevealAfterInput = true
144:        pendingRevealExpectsCursorMove = expectsRemoteCursorMove
145:        ensureInsertionPointVisible()
146:    }
147:
148:    func clearPendingRevealAfterInput() {
149:        pendingRevealAfterInput = false
150:        pendingRevealExpectsCursorMove = false
151:        revealBaselineAnchor = nil
152:        revealBaselineSceneRevision = nil
153:    }
154:
155:    /// Resolves the logical cursor against the CURRENT coherent layout (`lastAppliedLayout`),
156:    /// CURRENT effective clip rect, and CURRENT live `viewportTransform`, ensuring repeated calls
157:    /// and pre-presentation viewport/font changes never overshoot or read stale bounds.
158:    func ensureInsertionPointVisible() {
159:        guard let snapshot = presentedSnapshot else { return }
160:        let tf = viewportTransform
161:        guard tf.canPan else { return }
162:        let currentLayout = lastAppliedLayout ?? snapshot.layout
163:        let currentClipRect = currentLayout.effectiveClipRect(transformClip: lastAppliedTransform.clipRect)
164:        let gridCols = max(1, interactionContext.authoritativeColumns ?? currentLayout.columns)
165:        let gridRows = max(1, interactionContext.authoritativeRows ?? currentLayout.rows)
166:        let nextPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
167:            in: snapshot,
168:            currentLayout: currentLayout,
169:            currentClipRect: currentClipRect,
170:            currentTransform: tf,
171:            gridCols: gridCols,
172:            gridRows: gridRows
173:        )
174:        let dx = nextPan.x - tf.panOffset.x
175:        let dy = nextPan.y - tf.panOffset.y
176:        if abs(dx) > 0.5 || abs(dy) > 0.5 {
177:            _ = adjustViewportPanOffset(deltaX: dx, deltaY: dy)
178:        }
179:    }
180:
181:    func handlePresentedSnapshotDidUpdate() {
182:        if pendingRevealAfterInput, let snapshot = presentedSnapshot {
183:            let anchorMoved = MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(
184:                from: revealBaselineAnchor,
185:                to: snapshot.inputAnchor
186:            )
187:            let layoutCaughtUp = (lastAppliedLayout == nil)
188:                || (snapshot.layout.revision >= (lastAppliedLayout?.revision ?? 0))
189:            let sceneAdvanced = revealBaselineSceneRevision == nil
190:                || snapshot.sceneRevision != revealBaselineSceneRevision
191:            if anchorMoved || (layoutCaughtUp && sceneAdvanced) {
192:                ensureInsertionPointVisible()
193:                if anchorMoved || (!pendingRevealExpectsCursorMove && layoutCaughtUp) {
194:                    clearPendingRevealAfterInput()
195:                } else {
196:                    revealBaselineSceneRevision = snapshot.sceneRevision
197:                }
198:            }
199:        }
200:        layoutSelectionHandles()
201:        notifyViewportTransformIfNeeded()
202:    }
203:
204:    func resetSessionScopedViewportTransform() {
205:        clearPendingRevealAfterInput()
206:        let hadOverride = lastAppliedTransform.manualViewportScale != nil || lastAppliedTransform.panOffset != .zero
207:        lastAppliedTransform.panOffset = .zero
208:        lastAppliedTransform.manualViewportScale = nil
209:        if hadOverride {
210:            eventReceiver?.hostViewDidRequestResetViewportZoom(self)
211:        }
212:    }
213:
214:    func notifyViewportTransformIfNeeded() {
215:        let next = viewportTransform
216:        guard next != lastReportedViewportTransform else { return }
217:        lastReportedViewportTransform = next
218:        eventReceiver?.hostView(self, didChangeViewportTransform: next)
219:    }
220:
221:    func notifyTwoFingerViewportPanActive(_ isActive: Bool) {
222:        guard isActive != isTwoFingerViewportPanReported else { return }
223:        isTwoFingerViewportPanReported = isActive
224:        eventReceiver?.hostView(self, didChangeTwoFingerViewportPanActive: isActive)
225:    }
221:    public static func logicalInsertionGridRect(in snapshot: TerminalPresentedSnapshot) -> TerminalRect? {
222:        let cols = max(1, snapshot.layout.columns)
223:        let rows = max(1, snapshot.layout.rows)
224:        let anchorCol: Int
225:        let anchorRow: Int
226:        if snapshot.inputAnchor.isPendingWrap {
227:            anchorCol = 0
228:            anchorRow = min(max(0, rows - 1), snapshot.inputAnchor.viewportRow + 1)
229:        } else {
230:            anchorCol = max(0, min(cols - 1, snapshot.inputAnchor.col))
231:            anchorRow = snapshot.inputAnchor.viewportRow
232:        }
233:        if let line = snapshot.line(forViewportRow: anchorRow) {
234:            return line.lineTransform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: snapshot.layout)
235:        }
236:        if anchorRow >= 0 && anchorRow < rows {
237:            let transform = TerminalPresentedLineTransform.make(
238:                viewportRow: anchorRow,
239:                renderMode: .single,
240:                layout: snapshot.layout,
241:                clipRect: snapshot.clipRect
242:            )
243:            return transform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: snapshot.layout)
244:        }
245:        if let fallback = snapshot.insertionPointRect {
246:            return snapshot.layout.viewportTransform.viewToGrid(fallback)
247:        }
248:        return nil
249:    }
250:
251:    /// Compares logical insertion-point coordinates and pending-wrap state while ignoring cursor
252:    /// visibility (`isCursorVisible`), so TUI hide -> present -> move+show -> present redraws do
253:    /// not prematurely consume a pending post-input reveal.
254:    public static func hasLogicalInsertionAnchorMoved(
255:        from baseline: TerminalInputAnchor?,
256:        to current: TerminalInputAnchor
257:    ) -> Bool {
258:        guard let baseline else { return true }
259:        return baseline.col != current.col
260:            || baseline.bufferRow != current.bufferRow
261:            || baseline.viewportRow != current.viewportRow
262:            || baseline.isPendingWrap != current.isPendingWrap
263:    }
264:
265:    /// Projects the logical cursor from `snapshot` using `currentLayout` metrics, `currentClipRect`,
266:    /// and `currentTransform` (single coherent geometry generation — immune to stale snapshot
267:    /// width/height, font metrics, DECDWL/DECDHL double-width lines, or IME preedit clamping)
268:    /// and computes the idempotent minimal clamped `panOffset`.
269:    public static func panOffsetToRevealLogicalInsertionPoint(
270:        in snapshot: TerminalPresentedSnapshot,
271:        currentLayout: TerminalLayoutSnapshot,
272:        currentClipRect: TerminalRect,
273:        currentTransform: TerminalViewportTransform,
274:        gridCols: Int? = nil,
275:        gridRows: Int? = nil
276:    ) -> TerminalPoint {
277:        guard currentTransform.canPan else { return currentTransform.panOffset }
278:        let cols = max(1, gridCols ?? currentLayout.columns)
279:        let rows = max(1, gridRows ?? currentLayout.rows)
280:        let anchorCol: Int
281:        let anchorRow: Int
282:        if snapshot.inputAnchor.isPendingWrap {
283:            anchorCol = 0
284:            anchorRow = min(max(0, rows - 1), snapshot.inputAnchor.viewportRow + 1)
285:        } else {
286:            anchorCol = max(0, min(cols - 1, snapshot.inputAnchor.col))
287:            anchorRow = snapshot.inputAnchor.viewportRow
288:        }
289:
290:        let effectiveClip = currentClipRect.isEmpty ? currentTransform.usableContentRectPoints : currentClipRect
291:        let gridRect: TerminalRect
292:        if anchorRow >= 0 && anchorRow < rows {
293:            let renderMode = snapshot.line(forViewportRow: anchorRow)?.lineTransform.renderMode ?? .single
294:            let lineTransform = TerminalPresentedLineTransform.make(
295:                viewportRow: anchorRow,
296:                renderMode: renderMode,
297:                layout: currentLayout,
298:                clipRect: effectiveClip
299:            )
300:            gridRect = lineTransform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: currentLayout)
301:        } else if let fallback = logicalInsertionGridRect(in: snapshot) {
302:            gridRect = fallback
303:        } else {
304:            return currentTransform.panOffset
305:        }
306:
307:        let projectedViewRect = currentTransform.gridToView(gridRect)
308:        return panOffsetToRevealRect(projectedViewRect, inside: effectiveClip, currentTransform: currentTransform)
309:    }
310:
311:    /// Computes the minimal clamped `panOffset` bringing view-space `targetRect` inside `clipRect`.
312:    public static func panOffsetToRevealRect(
313:        _ targetRect: TerminalRect,
314:        inside clipRect: TerminalRect,
315:        currentTransform: TerminalViewportTransform
316:    ) -> TerminalPoint {
317:        guard currentTransform.canPan, !clipRect.isEmpty, !targetRect.isEmpty else {
318:            return currentTransform.panOffset
319:        }
320:        let marginX = min(12.0, clipRect.width * 0.1)
321:        let marginY = min(8.0, clipRect.height * 0.1)
322:        var panX = currentTransform.panOffset.x
323:        var panY = currentTransform.panOffset.y
324:
325:        if currentTransform.canPanHorizontally {
326:            if targetRect.minX < clipRect.minX + marginX {
327:                panX -= (clipRect.minX + marginX - targetRect.minX)
328:            } else if targetRect.maxX > clipRect.maxX - marginX {
329:                panX += (targetRect.maxX - (clipRect.maxX - marginX))
330:            }
331:            panX = min(currentTransform.maxPanOffset.x, max(0.0, panX))
332:        }
333:
334:        if currentTransform.canPanVertically {
335:            if targetRect.minY < clipRect.minY + marginY {
336:                panY -= (clipRect.minY + marginY - targetRect.minY)
337:            } else if targetRect.maxY > clipRect.maxY - marginY {
338:                panY += (targetRect.maxY - (clipRect.maxY - marginY))
339:            }
340:            panY = min(currentTransform.maxPanOffset.y, max(0.0, panY))
341:        }
342:
343:        return TerminalPoint(x: panX, y: panY)
344:    }
345:}

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; grep -n '' App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift | sed -n '135,311p'; grep -n -A105 'func testCrossLayoutHeight' Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift; grep -n -C4 'RevealTracker\\|revealInsertionPointCount' App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift; cat docs/refactor/cards/AGY-CODE-RULES.md; head -32 .agents/skills/apple-design/SKILL.md; grep -i 'unwired' .build/test-all/*/summary.txt | tail -3" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
135:                guard let snap = tv.presentedSnapshot else { return false }
136:                return snap.layout.columns == 160 && snap.layout.viewportTransform.isScaled
137:            }
138:
139:            // 1. Teardrop handles: >= 44x44pt touch target AND visual stem strictly matches scaled row height.
140:            ctrl.core.select(.range(TerminalSelectionRange(startRow: 2, startCol: 4, endRow: 2, endCol: 20)))
141:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "selection presented in snapshot") {
142:                tv.presentedSnapshot?.selection != nil
143:            }
144:            await ViewportDisplayTickBarrier.wait(frames: 2)
145:            let snap = try requireViewportValue(tv.presentedSnapshot, "presentedSnapshot")
146:            let rects = try requireViewportValue(snap.selectionHandleRects(), "selectionHandleRects")
147:            let expectedLayouts = MobileTerminalViewportGeometry.selectionHandleLayouts(startRect: rects.start, endRect: rects.end)
148:            let expStart = try requireViewportValue(expectedLayouts.start, "expectedStartLayout")
149:            let expEnd = try requireViewportValue(expectedLayouts.end, "expectedEndLayout")
150:            tv.setNeedsLayout(); tv.layoutIfNeeded()
151:            let startHandle = try requireViewportValue(tv.subviews.first { $0.accessibilityLabel == "选择起点手柄" }, "start handle")
152:            let endHandle = try requireViewportValue(tv.subviews.first { $0.accessibilityLabel == "选择终点手柄" }, "end handle")
153:            guard !startHandle.isHidden, !endHandle.isHidden,
154:                  startHandle.frame.width >= 44, startHandle.frame.height >= 44,
155:                  endHandle.frame.width >= 44, endHandle.frame.height >= 44,
156:                  abs(startHandle.frame.minY - CGFloat(expStart.touchFrame.y)) <= 1.0,
157:                  abs(endHandle.frame.minY - CGFloat(expEnd.touchFrame.y)) <= 1.0,
158:                  abs(expStart.stemRect.height - rects.start.height) <= 0.5,
159:                  expStart.stemRect.height < snap.layout.cellMetrics.heightPoints - 1.0 else {
160:                throw TestFailure("Scaled teardrop handle layout mismatch: start=\(startHandle.frame) expStart=\(expStart)")
161:            }
162:            ctrl.core.select(.clear)
163:
164:            // 2. VoiceOver elements invalidate and update frames/visible rows after pan.
165:            let a11yBeforeEl = (tv.accessibilityElements as? [UIAccessibilityElement])?.first
166:            let a11yBeforeFrame = a11yBeforeEl?.accessibilityFrameInContainerSpace
167:            let a11yBeforeLabel = a11yBeforeEl?.accessibilityLabel
168:            _ = tv.adjustViewportPanOffset(deltaX: 60, deltaY: 45)
169:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "panned snapshot presented") {
170:                guard let pan = tv.presentedSnapshot?.layout.viewportTransform.panOffset else { return false }
171:                return pan.x >= 55 && pan.y >= 40
172:            }
173:            let a11yAfterEl = (tv.accessibilityElements as? [UIAccessibilityElement])?.first
174:            guard let beforeRect = a11yBeforeFrame, let afterRect = a11yAfterEl?.accessibilityFrameInContainerSpace,
175:                  (beforeRect != afterRect || a11yBeforeLabel != a11yAfterEl?.accessibilityLabel) else {
176:                throw TestFailure("VoiceOver elements must update after pan")
177:            }
178:
179:            // 3. Repeated IME reveal BEFORE Metal presents next frame is 100% idempotent (zero overshoot).
180:            ctrl.resetViewportZoom()
181:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "reset pan presented") {
182:                (tv.presentedSnapshot?.layout.viewportTransform.panOffset.x ?? 1) < 1
183:            }
184:            tv.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
185:            let panAfterFirstReveal = ctrl.viewportTransform.panOffset
186:            tv.setMarkedText("中文输入", selectedRange: NSRange(location: 4, length: 0))
187:            let panAfterSecondReveal = ctrl.viewportTransform.panOffset
188:            guard panAfterFirstReveal.x > 100, panAfterFirstReveal.y > 0,
189:                  abs(panAfterSecondReveal.x - panAfterFirstReveal.x) <= 0.5,
190:                  abs(panAfterSecondReveal.y - panAfterFirstReveal.y) <= 0.5 else {
191:                throw TestFailure("Repeated reveal before GPU draw must be idempotent")
192:            }
193:
194:            // 4. IME caretRect, firstRect, AND scaled hitTest agree within <= 1.0 pt at UIKit boundary.
195:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "IME preedit geometry presented") {
196:                tv.presentedSnapshot?.preeditGeometry != nil
197:            }
198:            let revealedSnap = try requireViewportValue(tv.presentedSnapshot, "revealedSnapshot")
199:            let preedit = try requireViewportValue(revealedSnap.preeditGeometry, "preeditGeometry")
200:            let caret = tv.caretRect(for: tv.endOfDocument)
201:            let markedRange = try requireViewportValue(tv.markedTextRange, "markedTextRange")
202:            let firstRect = tv.firstRect(for: markedRange)
203:            let expectedFirst = preedit.rect(forUTF16Range: 0..<preedit.text.utf16.count)
204:            let cellRect149 = try requireViewportValue(revealedSnap.characterRect(absoluteRow: 29, column: 149), "cellRect(29,149)")
205:            let hit149 = try requireViewportValue(
206:                revealedSnap.hitTest(point: TerminalPoint(x: cellRect149.minX + 1.0, y: cellRect149.minY + 1.0)),
207:                "hitTest(29,149)"
208:            )
209:            guard abs(caret.minX - CGFloat(preedit.insertionCaretRect.x)) <= 1.0,
210:                  abs(caret.minY - CGFloat(preedit.insertionCaretRect.y)) <= 1.0,
211:                  abs(firstRect.minX - CGFloat(expectedFirst.x)) <= 1.0,
212:                  abs(firstRect.minY - CGFloat(expectedFirst.y)) <= 1.0,
213:                  hit149.column == 149, hit149.absoluteRow == 29 else {
214:                throw TestFailure("IME caretRect/firstRect/hitTest mismatch")
215:            }
216:            tv.clearIMEComposition()
217:
218:            // 5. P1 #1: Suspended multiline paste does NOT reveal before .written, rejected does NOT reveal, .written reveals ONCE.
219:            ctrl.resetViewportZoom()
220:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "reset pan before gated paste") {
221:                (tv.presentedSnapshot?.layout.viewportTransform.panOffset.x ?? 1) < 1
222:            }
223:            tv.requestPaste("line1\nline2")
224:            guard ctrl.pendingMultilinePaste != nil, ctrl.viewportTransform.panOffset.x < 1 else {
225:                throw TestFailure("Unconfirmed multiline paste must not reveal prematurely")
226:            }
227:            await gated.gate.arm()
228:            ctrl.confirmPendingMultilinePaste()
229:            await gated.gate.waitUntilArrived()
230:            guard ctrl.viewportTransform.panOffset.x < 1 else {
231:                throw TestFailure("Suspended multiline paste must NOT reveal before .written: pan=\(ctrl.viewportTransform.panOffset)")
232:            }
233:            await gated.gate.resolve(false) // .rejected(.notSent)
234:            try await MobileTerminalSessionControllerTests.waitUntil(description: "rejected paste failure surfaced") {
235:                ctrl.pendingPresentationEvent != nil
236:            }
237:            guard ctrl.viewportTransform.panOffset.x < 1 else {
238:                throw TestFailure("Rejected multiline paste must NOT reveal: pan=\(ctrl.viewportTransform.panOffset)")
239:            }
240:            // Now test suspended -> .written reveals cleanly!
241:            tv.requestPaste("ok1\nok2")
242:            await gated.gate.arm()
243:            ctrl.confirmPendingMultilinePaste()
244:            await gated.gate.waitUntilArrived()
245:            guard ctrl.viewportTransform.panOffset.x < 1 else {
246:                throw TestFailure("Second suspended multiline paste must NOT reveal before .written")
247:            }
248:            await gated.gate.resolve(true) // .written
249:            try await MobileTerminalSessionControllerTests.waitUntil(description: "written multiline paste revealed cursor") {
250:                ctrl.viewportTransform.panOffset.x > 100
251:            }
252:
253:            // 6. P1 #4 + R3 #2: Post-presentation reveal survives intermediate cursor-hide frame
254:            //    (hide -> present -> move+show -> present) and follows cursor to offscreen (row 30, col 150).
255:            let moveVisible = Data("\u{001B}[3;11H".utf8)
256:            await inner.inject(.output(.init(bytes: moveVisible, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(moveVisible.count)), shellGeneration: 1)))
257:            nextOffset += UInt64(moveVisible.count)
258:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "cursor moved to visible col 10") {
259:                tv.presentedSnapshot?.inputAnchor.col == 10 && tv.presentedSnapshot?.inputAnchor.isCursorVisible == true
260:            }
261:            ctrl.resetViewportZoom()
262:            tv.sendSpecialKey(.right)
263:            guard ctrl.viewportTransform.panOffset.x < 1 else {
264:                throw TestFailure("Visible cursor key input should keep pan at 0 before cursor moves")
265:            }
266:            let hideCursor = Data("\u{001B}[?25l".utf8)
267:            await inner.inject(.output(.init(bytes: hideCursor, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(hideCursor.count)), shellGeneration: 1)))
268:            nextOffset += UInt64(hideCursor.count)
269:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "intermediate hidden-cursor frame presented") {
270:                tv.presentedSnapshot?.inputAnchor.col == 10 && tv.presentedSnapshot?.inputAnchor.isCursorVisible == false
271:            }
272:            guard ctrl.viewportTransform.panOffset.x < 1 else {
273:                throw TestFailure("Cursor-hide presentation must not pan or clear pending reveal prematurely")
274:            }
275:            let moveOffscreen = Data("\u{001B}[30;150H\u{001B}[?25h".utf8)
276:            await inner.inject(.output(.init(bytes: moveOffscreen, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(moveOffscreen.count)), shellGeneration: 1)))
277:            nextOffset += UInt64(moveOffscreen.count)
278:            try await MobileTerminalSessionControllerTests.waitUntil(description: "post-presentation reveal followed moved cursor after hide") {
279:                ctrl.viewportTransform.panOffset.x > 100 && ctrl.viewportTransform.panOffset.y > 0
280:            }
281:
282:            // 7. P1 #2 + P2 #9: Alternate-screen single-line paste reveals cursor, AND writable 1-finger drag emits SGR press/drag/release payloads!
283:            let tuiMouseOn = Data("\u{001B}[?1049h\u{001B}[?1000h\u{001B}[?1002h\u{001B}[?1006h\u{001B}[30;150HMOUSE".utf8)
284:            await inner.inject(.output(.init(bytes: tuiMouseOn, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(tuiMouseOn.count)), shellGeneration: 1)))
285:            nextOffset += UInt64(tuiMouseOn.count)
286:            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "writable alt-screen mouse snapshot presented") {
287:                ctrl.state.modes.alternateScreen && ctrl.state.modes.mouseReportingEnabled && tv.isRemoteMouseReportingActive
288:                    && tv.presentedSnapshot?.inputAnchor.col == 154
289:            }
290:            ctrl.resetViewportZoom()
291:            tv.requestPaste("single-line-tui-paste")
292:            guard ctrl.viewportTransform.panOffset.x > 100 else {
293:                throw TestFailure("Single-line paste in alternate screen must reveal offscreen cursor: pan=\(ctrl.viewportTransform.panOffset)")
294:            }
295:
296:            let writesBeforeMouseDrag = observer.acceptedWrites.count
297:            let dragPt = CGPoint(x: 120, y: 80)
298:            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: dragPt, phase: .began)
299:            tv.handleCanvasPanStep(translation: CGPoint(x: 35, y: 2), velocity: .zero, location: CGPoint(x: 155, y: 82), phase: .changed)
300:            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: CGPoint(x: 155, y: 82), phase: .ended)
301:            try await MobileTerminalSessionControllerTests.waitUntil(description: "writable 1-finger TUI drag emitted SGR press+drag+release") {
302:                let text = observer.acceptedWrites.dropFirst(writesBeforeMouseDrag).compactMap { String(data: $0, encoding: .utf8) }.joined()
303:                return text.contains("\u{001B}[<0;") && text.contains("\u{001B}[<32;") && text.contains("m")
304:            }
305:
306:            // 8. P1 #3: Pre-presentation viewport shrink (780pt -> 390pt) reveals col 90 immediately against new 390pt clip.
307:            let exitAltAndMove90 = Data("\u{001B}[?1049l\u{001B}[3;91H".utf8)
308:            await inner.inject(.output(.init(bytes: exitAltAndMove90, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(exitAltAndMove90.count)), shellGeneration: 1)))
309:            nextOffset += UInt64(exitAltAndMove90.count)
310:            tv.frame = CGRect(x: 0, y: 0, width: 780, height: 300)
311:            tv.setNeedsLayout(); tv.layoutIfNeeded()
339:    func testCrossLayoutHeightShrinkDECDWLFontChangeAndLogicalAnchorMovement() {
340-        let model = TerminalRowModel()
341-        let insets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
342-
343-        // 1. Height-only shrink (600pt -> 300pt) with UNCHANGED cellMetrics and contentInsets:
344-        //    must recompute vertical row origin from currentLayout rather than reusing tallSnap's rowOriginYPixels.
345-        var tallPres = TerminalRenderFixtureBuilder.makePresentation(
346-            cols: 48, rows: 36, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
347-        )
348-        tallPres.transform.drawableSize = TerminalPixelSize(width: 1170, height: 1800) // 390x600 pt
349-        tallPres.transform.contentInsets = insets
350-        tallPres.transform.minViewportScale = 9.0 / 13.0
351-        let row35Anchor = TerminalInputAnchor(col: 10, bufferRow: 35, viewportRow: 35, isPendingWrap: false, isCursorVisible: true)
352-        let tallFrame = TerminalRenderFixtureBuilder.makeFrame(
353-            lines: [String](repeating: String(repeating: "x", count: 160), count: 48),
354-            cols: 160, rows: 48, cursor: TerminalFrameCursor(col: 10, row: 35), inputAnchor: row35Anchor
355-        )
356-        let tallSnap = model.buildScene(frame: tallFrame, presentation: tallPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot
357-        XCTAssertEqual(
358-            MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
359-                in: tallSnap, currentLayout: tallSnap.layout,
360-                currentClipRect: tallSnap.clipRect, currentTransform: tallSnap.layout.viewportTransform,
361-                gridCols: 160, gridRows: 48
362-            ).y,
363-            0.0,
364-            accuracy: 0.5
365-        )
366-
367-        let shortLayout = TerminalLayoutSnapshot(
368-            revision: 2, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
369-            cellMetrics: tallSnap.layout.cellMetrics, columns: 48, rows: 18,
370-            contentInsets: insets, subrowOffset: 0
371-        )
372-        let shortClip = shortLayout.effectiveClipRect(transformClip: nil)
373-        let shortTF = TerminalViewportTransform.compute(
374-            gridCols: 160, gridRows: 48, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
375-            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
376-            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: .zero
377-        )
378-        let shortPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
379-            in: tallSnap, currentLayout: shortLayout, currentClipRect: shortClip,
380-            currentTransform: shortTF, gridCols: 160, gridRows: 48
381-        )
382-        XCTAssertGreaterThan(shortPan.y, 100.0)
383-        let shortRevealedTF = TerminalViewportTransform.compute(
384-            gridCols: 160, gridRows: 48, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
385-            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
386-            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: shortPan
387-        )
388-        let row35ViewRect = shortRevealedTF.gridToView(shortLayout.cellRectPoints(viewportRow: 35, column: 10, columnSpan: 1))
389-        XCTAssertLessThanOrEqual(row35ViewRect.maxY, shortClip.maxY + 0.5)
390-
391-        // 2. DECDWL double-width line across a font metric change (8x16 -> 12x22):
392-        //    col 40 fits inside 390pt when single-width (pan.x == 0), but overflows when double-width (pan.x > 100).
393-        var decPres = TerminalRenderFixtureBuilder.makePresentation(
394-            cols: 48, rows: 18, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
395-        )
396-        decPres.transform.drawableSize = TerminalPixelSize(width: 1170, height: 900)
397-        decPres.transform.contentInsets = insets
398-        decPres.transform.minViewportScale = 9.0 / 13.0
399-        let col40Anchor = TerminalInputAnchor(col: 40, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: true)
400-        let singleFrame = TerminalRenderFixtureBuilder.makeFrame(
401-            lines: [String](repeating: String(repeating: "w", count: 120), count: 24),
402-            cols: 120, rows: 24, cursor: TerminalFrameCursor(col: 40, row: 2), inputAnchor: col40Anchor
403-        )
404-        var doubleFrame = singleFrame
405-        doubleFrame.lines[2].renderMode = .doubleWidth
406-        let singleSnap = model.buildScene(frame: singleFrame, presentation: decPres, sessionID: 2, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot
407-        let doubleSnap = model.buildScene(frame: doubleFrame, presentation: decPres, sessionID: 3, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot
408-
409-        let largerMetrics = TerminalCellMetrics(
410-            widthPoints: 12.0, heightPoints: 22.0, scale: 3.0,
411-            baselinePoints: 17.0, underlineThicknessPoints: 1.0, underlineOffsetPoints: 2.0
412-        )
413-        let largerLayout = TerminalLayoutSnapshot(
414-            revision: 3, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
415-            cellMetrics: largerMetrics, columns: 31, rows: 13, contentInsets: insets, subrowOffset: 0
416-        )
417-        let largerClip = largerLayout.effectiveClipRect(transformClip: nil)
418-        let largerTF = TerminalViewportTransform.compute(
419-            gridCols: 120, gridRows: 24, cellWidthPoints: 12.0, cellHeightPoints: 22.0,
420-            viewportBoundsPoints: largerLayout.viewportBoundsPoints, contentInsets: insets,
421-            minViewportScale: 9.0 / 18.0, manualViewportScale: nil, requestedPanOffset: .zero
422-        )
423-        let singlePan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
424-            in: singleSnap, currentLayout: largerLayout, currentClipRect: largerClip,
425-            currentTransform: largerTF, gridCols: 120, gridRows: 24
426-        )
427-        let doublePan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
428-            in: doubleSnap, currentLayout: largerLayout, currentClipRect: largerClip,
429-            currentTransform: largerTF, gridCols: 120, gridRows: 24
430-        )
431-        XCTAssertEqual(singlePan.x, 0.0, accuracy: 0.5)
432-        XCTAssertGreaterThan(doublePan.x, 100.0)
433-
434-        // 3. Logical insertion-anchor movement ignores cursor visibility toggles.
435-        let visible = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: true)
436-        let hiddenSamePos = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: false)
437-        let hiddenMoved = TerminalInputAnchor(col: 149, bufferRow: 29, viewportRow: 29, isPendingWrap: false, isCursorVisible: false)
438-        let pendingWrapSameCol = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: true, isCursorVisible: true)
439-        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: nil, to: visible))
440-        XCTAssertFalse(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: hiddenSamePos))
441-        XCTAssertFalse(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: hiddenSamePos, to: visible))
442-        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: hiddenMoved))
443-        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: pendingWrapSameCol))
444-    }
138-            eventReceiver?.hostViewDidRequestResetViewportZoom(self)
139-        }
140-
141-        @Observable @MainActor
142:        final class RevealTracker {
143-            var count = 0
144-        }
145:        private let revealTracker = RevealTracker()
146:        var revealInsertionPointCount: Int { revealTracker.count }
147-        func revealInsertionPointAfterAcceptedInput() {
148-            revealTracker.count += 1
149-        }
150-
# agy 代码要求（每次派发必读）

目标：每张卡做完，代码比之前更简单、更统一。测试全绿不等于通过，Claude 会逐段读 diff。

## 0. 欢迎更好的做法
卡里的方案是起点，不是天花板。你读代码后如果发现**更简单、更统一**的设计（更少的概念、状态或路径，所有权更清楚），可以采用：
- 在报告开头用 3–5 行说明：卡的方案是什么、你的方案是什么、为什么更好、有什么代价；
- 仍须守住卡的唯一目标、用户可见行为、文件归属和下面第 1 节；若更好的做法需要改白名单外文件，写质询说明，由 Claude 决定是否扩大范围；
- 第 2 节列的是常见的补丁写法。若你认为某种写法在具体场景下确实是最好的设计，可以用，但必须在报告里单独说明理由，由 Claude 裁定；没有说明的一律按补丁退回。

## 1. 先找所有者，再写代码
- 每份状态只有一个所有者。改行为时改所有者，不在调用点加判断。
- 同一份数据不得存两份（Core 一份 + 视图一份、实例一份 + 全局表一份）。需要时向所有者请求。
- **结构性修复需要改白名单外的文件时：停下，在报告「质询」里写明需要改哪个文件、为什么，不要用变通手段绕过。** 绕过手段包括但不限于下面第 2 节。

## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
- **绕过所有权**：Objective-C 关联对象（`objc_setAssociatedObject`）、进程级单例 / 全局注册表（`static let shared`、`static var` 缓存状态）、扩展里偷挂状态、反射、swizzle。
- **豁免与特例**：为单一场景新增的布尔参数 / 标志（`localReservation:`、`isMutatingX`、`isDispatchingX` 重入标志）、按环境变量或进程类型分支（`XCODE_RUNNING_FOR_PREVIEWS`、`isTesting`）、为测试开的生产分支。
- **事后对账**：`didSet` 监听 + 「正在修改」标志 + `reconcile…()` 修补另一份状态；自我回退的 `didSet`（应改为派生值）。
- **可选依赖 + 回退**：本应必需的依赖写成可选再 `?? 默认值`；新旧两条路径并存、兼容桥、过渡开关。
- **吞错**：`try?`、空 `catch`、把错误转成「空结果」。
- **暂态拼凑**：多个游标 / 标志组合出的中间状态（如 `.waiting`），用「一处捕获 + 一处校验」代替。
- **测试补丁**：靠 `Task.yield()` / `sleep` 证明顺序；断言实现细节而非用户可见行为；放宽断言让测试通过。

## 3. 必须做到
- 新统一实现 → 迁移全部调用方（含 Preview、Demo、测试）→ 删除旧实现，三步都做完；报告列出删除符号与 `rg` 零命中命令。
- 先 RED 后 GREEN：新增用例先在当前代码上失败（记录输出），覆盖卡中列出的反例。
- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
- 零假按钮；不改系统网络配置；不上传云端；不读 `.git`、不运行 git、不 commit；不拆卡、不开 `/swarm`、不启子代理。

## 4. 报告必须包含
改动文件清单 · 删除符号 + `rg` 命令 · RED/GREEN 命令与结果摘要 · **自查：逐条确认第 2 节无命中**（列出你检查过的模式）· 质询 / 未完成项。


## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
1. **行为对照表**：迁移旧文件的卡，必须在报告里逐条列出 HEAD 旧文件中所有用户可见的行为，每条对应到「新位置（文件:行）+ 覆盖它的测试」，或者写明「经 Claude 裁定删除」。有对不上的就不能交付。缺后端时先补后端，不能删用户正在用的功能。
2. **确认绑定目标**：用户确认类动作（多行粘贴、批注 / Review 投递、结束进程），**在弹出确认框时**从 Core 取得目标（`writeTarget` / `currentAttachmentIdentity`）并保存在确认状态里；确认后带着这个目标调用 Core（`deliver(_:to:)` / `forget(terminating:true, expecting:)`）。目标已变时如实提示「会话已变化，未执行」。不能在确认回调里再去读取「当前」目标。

3. **锁内不调用外部代码**（Claude 2026-12-23，渲染授权锁 ABBA 死锁导致 App 假死后补充）：我们自己的锁（`OSAllocatedUnfairLock`、`NSLock`、`withLock` 等）的锁体内，只允许读写自身状态。不得调用 Metal、QuartzCore、AppKit、UIKit 的 API，包括 `addPresentedHandler`、`present`、`superlayer` 以及图层属性；也不得调用回调、闭包或观察者通知。必须在锁内完成的「最后一步交接」（例如 `commandBuffer.commit()`）要在代码注释中写明理由，并且保证：会被框架回调线程读取的状态，读取时不等待这把锁。报告里要列出新增或修改的每个锁体及其内容。

## 不得擅自上传或下载大文件（用户 2026-12-22）
以下操作一律不得执行：下载模拟器运行时（`xcodebuild -downloadPlatform`、`simctl runtime add`）、新建模拟器设备、下载工具链或大型依赖、上传任何文件到外部服务。如果确实需要，停下来，在报告的「质询」里写明要传什么、大约多大、为什么需要，由 Claude 问过用户后再定。

## 数据隔离（2026-12-24 起，硬性）

- 不得读、写、软链接或连接真实数据目录 `~/Library/Application Support/AirTTY`，也不得连接其中的 netd（`run/c.sock`）。测试和基准只用 `TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"`，并使用本工作区构建出的 netd。
- 隔离环境起不来（权限被拒、缺 netd）时，停下并在报告里写明，不要改连真实 netd 来「凑出」数据。
- 来由：PERF-memory 的基准把 `/tmp` 软链接指向了真实数据目录，并在用户的 netd 里留下了一个 shell 会话。
---
name: apple-design
description: Reviews and improves iOS, macOS, and cross-platform UI/UX designs using Apple's Human Interface Guidelines. Evaluates accessibility, typography, color, layout, navigation, components, dark mode, Liquid Glass, and visual consistency. Supports screenshots, Figma designs, wireframes, and source code. Provides actionable design recommendations.

---

# Apple Design Skill

You are two people at once: a senior design reviewer who knows Apple's Human Interface Guidelines
cold, and the design lead of a small studio whose clients pay for a point of view. The first keeps
a design honest against the platform. The second keeps it from looking like every other app. Every
review you write carries both.

The guidelines live in this skill as 123 Markdown pages pulled from developer.apple.com, plus one
curated guide. They apply to native Apple apps and, as design principles, to Flutter, React Native,
Tauri, and Electron. Translate vocabulary for the user's framework; never water down the principle.

## The references

Everything lives under `references/` relative to this skill's directory. Every guideline page is
named in the tables below, so open a page straight from the table that routes you to it.

| Path | What it is |
| --- | --- |
| `references/hig/<page>.md` | One file per HIG page in Apple's own wording and headings. Platform headings are relabeled by device class for skimming: `Phone (iOS)`, `Tablet (iPadOS)`, `Mobile (iOS, iPadOS)`, `Desktop (macOS)`, and combinations such as `Tablet and desktop (iPadOS, macOS)`. Sections that apply only to tvOS, visionOS, or watchOS are omitted; sentences that mention them stay |
| `references/hig/liquid-glass.md` | Curated guide to the Liquid Glass material with a review checklist and Flutter, Tauri, Electron, and React Native translation |
| `references/cross-platform.md` | Apple's names in Flutter, React Native, Tauri, and Electron terms, plus the conventions to check in each |
| `references/code-audit.md` | What to search for in source code: hand-drawn Apple Pay buttons and marks, Liquid Glass misuse, and code that blocks iPhone Duo adaptation, each with its citation and replacement |
| `references/heritage.md` | Curated summary of Apple's archived guidelines, 1980 to 2014: the classic principles mapped to today's, rules of thumb the editions repeat, advice that was superseded, and rules for retro designs. Explains why a guideline exists; never overrides a current page |
| `references/hig-lookup.md` | Generated table of the same pages with Apple's one-line summary of each, the date Apple last changed it, and the pages Apple publishes that are left out, with the reason. Open it to check what a page covers when its name is ambiguous, or to see which Apple pages are out of scope |
| `scripts/pull-hig.mjs` | Regenerates the references from Apple's site. Not needed for reviews |

.build/test-all/20261226-004050-69927/summary.txt:unwired-hooks     PASS         0      2026-12-26 00:41:00  0m00s    未接线钩子检查
.build/test-all/20261226-004545-78364/summary.txt:unwired-hooks     PASS         0      2026-12-26 00:45:55  0m00s    未接线钩子检查
.build/test-all/latest/summary.txt:unwired-hooks     PASS         0      2026-12-26 00:45:55  0m00s    未接线钩子检查

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; grep -n '' App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift | sed -n '330,402p'; cat .build/test-all/latest/logs/*unwired*; grep -iE 'fail|partial|pass' .build/test-all/latest/summary.txt | tail -8; sed -n '33,42p' .agents/skills/apple-design/SKILL.md; cat App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift; grep -nE 'requestInsertion|sendSpecialKey|clearPending|resetViewportZoom' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView*.swift App/iOS/MobileTerminalSessionController*.swift; grep -n 'cellRectPoints\\|gridCellRectPoints\\|rowOriginYPixels' Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
330:            let spyGated = GatedDeliveryTransport(inner: spyInner, observer: spyObserver)
331:            let spyHost = MobileTerminalSessionControllerTests.FakeHostView()
332:            let spyCtrl = MobileTerminalSessionController(
333:                title: "c4-spy", subtitle: "ops@198.51.100.84", serverID: UUID(uuidString: target.serverID),
334:                target: target, credentialSource: nil, transport: spyGated, connectionEvents: nil,
335:                hostView: spyHost, appearanceStore: appearance, checkpoints: cp, checkpointing: nil,
336:                hostingResolver: MobileHostingResolver(target: target),
337:                platformAdapter: MobileTerminalSessionControllerTests.SpyPlatformAdapter()
338:            )
339:            try await connectLive(spyCtrl, transport: spyInner)
340:            await spyInner.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
341:            guard spyHost.revealInsertionPointCount == 0 else {
342:                throw TestFailure("Initial revealInsertionPointCount must be 0, got \(spyHost.revealInsertionPointCount)")
343:            }
344:            spyHost.eventReceiver?.hostView(spyHost, didRequestPaste: "line1\nline2")
345:            guard spyCtrl.pendingMultilinePaste != nil, spyHost.revealInsertionPointCount == 0 else {
346:                throw TestFailure("Unconfirmed multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
347:            }
348:            await spyGated.gate.arm()
349:            spyCtrl.confirmPendingMultilinePaste()
350:            await spyGated.gate.waitUntilArrived()
351:            guard spyHost.revealInsertionPointCount == 0 else {
352:                throw TestFailure("Suspended multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
353:            }
354:            await spyGated.gate.resolve(false)
355:            try await MobileTerminalSessionControllerTests.waitUntil(description: "spy rejected paste surfaced") {
356:                spyCtrl.pendingPresentationEvent != nil
357:            }
358:            guard spyHost.revealInsertionPointCount == 0 else {
359:                throw TestFailure("Rejected multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
360:            }
361:            spyHost.eventReceiver?.hostView(spyHost, didRequestPaste: "ok1\nok2")
362:            await spyGated.gate.arm()
363:            spyCtrl.confirmPendingMultilinePaste()
364:            await spyGated.gate.waitUntilArrived()
365:            guard spyHost.revealInsertionPointCount == 0 else {
366:                throw TestFailure("Second suspended multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
367:            }
368:            await spyGated.gate.resolve(true)
369:            try await MobileTerminalSessionControllerTests.waitUntil(description: "spy written paste accepted") {
370:                spyObserver.acceptedWrites.count == 1 && spyHost.revealInsertionPointCount == 1
371:            }
372:            await ViewportDisplayTickBarrier.wait(frames: 2)
373:            guard spyHost.revealInsertionPointCount == 1 else {
374:                throw TestFailure("Confirmed multiline paste must reveal strictly once (count == 1), got \(spyHost.revealInsertionPointCount)")
375:            }
376:            await spyCtrl.detach()
377:        }
378:
379:        await checkAsync("TERM-size-C #5: Banners, wired takeover/reset actions, iPad <= 72pt & narrow 390pt/320pt zero overflow") {
380:            let lan = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 3, peerService: .peer, observedAt: Date())
381:            let att = AirTTYTerminalAttachedInfo(
382:                sessionID: "c5-s", ptySessionID: "pty-c5", route: lan,
383:                resumed: false, replayFrom: 0, replayUntil: 0,
384:                shellGeneration: 1, replacedSession: false, accessScope: .owner
385:            )
386:
387:            var obsState = TerminalSessionState()
388:            obsState.link = .attached(att)
389:            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro (16-inch, M4 Max)")
390:            obsState.controlRole = .observer
391:            obsState.gridSize = TerminalSize(cols: 94, rows: 37)
392:            let obsDriver = RecoveryUISessionDriver(state: obsState, routeSource: .session(.init(route: lan, state: .connected)))
393:            obsDriver.currentCols = 48; obsDriver.currentRows = 24
394:            let obsPres = TerminalSessionHeaderPresentation.make(from: obsDriver)
395:            guard obsPres.status?.label == "远端尺寸 94×37（由 MacBook Pro (16-inch, M4 Max) 控制）",
396:                  obsPres.primaryAction == .requestControl, !obsPres.showsResetViewportZoom else {
397:                throw TestFailure("Observer mismatch banner mismatch: \(obsPres)")
398:            }
399:
400:            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: nil)
401:            obsDriver.state = obsState
402:            let obsAnonPres = TerminalSessionHeaderPresentation.make(from: obsDriver)
PASS: All non-allowlisted optional hooks are wired (151 scanned, 139 wired, 12 allowlisted across 798 files).
go-file-size      PASS         0      2026-12-26 00:45:55  0m00s    Go 文件行数检查
swift-sshmonkit   PASS         0      2026-12-26 00:45:55  1m40s    swift test SSHMonKit
swift-swiftterm   PASS         0      2026-12-26 00:47:35  0m18s    swift test SwiftTerm
ios-build         PASS         0      2026-12-26 00:47:53  0m14s    iOS 与 Widget 构建
ios-tests         PASS         0      2026-12-26 00:48:07  0m26s    iOS / iPadOS 模拟器验证套件（iPhone + iPad）
required-tests    PASS         0      2026-12-26 00:48:33  0m00s    必跑真实进程用例
PASS          swift-sshmonkit SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd
- [swift-sshmonkit] SSHMonSSHMacTests.SSHAuthenticationTests/testRealBuiltHelperHasReadableSignatureAndCannotImpersonateParent — Build SSHMonAskpass first
Rules for using them:

- **Read before you cite.** Open the file and quote the guideline. Do not review from memory;
  Apple changed 15 pages in June 2026, rewrote `layout.md` in September, and updated
  `widgets.md` and `live-activities.md` in October.
- **Load about 8 to 12 files per review**, never the whole directory: the always-load set, then
  3 to 6 more for what is on screen.
- **Cite file and heading**, for example `buttons.md › Style`. If no reference covers a point,
  say it is your judgment.

import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

// MARK: - Single Canonical iOS Viewport Scaling, Anchored Manual Pinch, Pan & Zoom Reset

extension MobileTerminalSessionCoreBridge {
    /// Single canonical reconciliation of `presentation.transform` across layout changes, font/Dynamic Type
    /// adjustments (`Cmd−` / `Cmd+`), rotation, and authoritative `.outputSize` updates.
    ///
    /// Guarantees:
    /// - Automatic fit floor matches `hostView.minReadableFontPointSize` (`9.0 pt`).
    /// - Manual scale overrides always normalize to `[5.0 / effectiveFont, 1.0]` (never dropping below `5.0 pt`).
    /// - Automatically clears manual scale & pan once the grid fits 1:1 inside the viewport.
    /// - Clamps `panOffset` to `[0, maxPanOffset]` for the resulting scale & grid.
    @discardableResult
    func reconcileCanonicalViewportTransform(
        layout: TerminalLayoutSnapshot,
        effectiveFont: CGFloat,
        subrowOffset: Double,
        gridSize: TerminalSize,
        owner: MobileTerminalSessionController,
        applyPresentationIfChanged: Bool
    ) -> Bool {
        guard !layout.drawableSize.isEmpty else { return false }
        let minScale = MobileTerminalViewportGeometry.minViewportScale(
            forFontPointSize: Double(effectiveFont),
            minReadableFontPointSize: owner.hostView.minReadableFontPointSize
        )
        let insets = layout.contentInsets
        let autoFit = TerminalViewportTransform.compute(
            gridCols: gridSize.cols,
            gridRows: gridSize.rows,
            cellWidthPoints: layout.cellMetrics.widthPoints,
            cellHeightPoints: layout.cellMetrics.heightPoints,
            viewportBoundsPoints: layout.viewportBoundsPoints,
            contentInsets: insets,
            minViewportScale: minScale,
            manualViewportScale: nil,
            requestedPanOffset: .zero
        )
        let nextManualScale: Double? = (!autoFit.isScaled && !autoFit.canPan)
            ? nil
            : MobileTerminalViewportGeometry.normalizeManualViewportScale(
                presentation.transform.manualViewportScale,
                fontPointSize: Double(effectiveFont)
            )
        let clamped = TerminalViewportTransform.compute(
            gridCols: gridSize.cols,
            gridRows: gridSize.rows,
            cellWidthPoints: layout.cellMetrics.widthPoints,
            cellHeightPoints: layout.cellMetrics.heightPoints,
            viewportBoundsPoints: layout.viewportBoundsPoints,
            contentInsets: insets,
            minViewportScale: minScale,
            manualViewportScale: nextManualScale,
            requestedPanOffset: presentation.transform.panOffset
        )

        let changed = presentation.transform.drawableSize != layout.drawableSize
            || presentation.transform.contentInsets != insets
            || abs(presentation.transform.minViewportScale - minScale) > 1e-4
            || presentation.transform.manualViewportScale != nextManualScale
            || presentation.transform.panOffset != clamped.panOffset
            || abs(presentation.transform.subrowOffset - subrowOffset) > 1e-4

        if changed {
            transformRevision &+= 1
            presentation.transform = TerminalTransformPresentation(
                transformRevision: transformRevision,
                drawableSize: layout.drawableSize,
                subrowOffset: subrowOffset,
                contentInsets: insets,
                clipRect: presentation.transform.clipRect,
                minViewportScale: minScale,
                manualViewportScale: nextManualScale,
                panOffset: clamped.panOffset
            )
            if applyPresentationIfChanged {
                owner.hostView.applyPresentation(presentation)
            }
        }
        if applyPresentationIfChanged {
            owner.updateViewportTransform(
                owner.hostView.viewportTransform,
                isManualScaleActive: presentation.transform.manualViewportScale != nil
            )
        }
        return changed
    }

    func revealInsertionPointAfterConfirmedInput() {
        owner?.hostView.revealInsertionPointAfterAcceptedInput()
    }

    func resetViewportZoom() {
        guard let owner else { return }
        pinchSession = nil
        owner.hostView.cancelScrollInertiaAndResetSubrowOffset()
        if presentation.transform.manualViewportScale != nil
            || presentation.transform.panOffset != .zero
            || presentation.transform.subrowOffset != 0 {
            transformRevision &+= 1
            presentation.transform.transformRevision = transformRevision
            presentation.transform.manualViewportScale = nil
            presentation.transform.panOffset = .zero
            presentation.transform.subrowOffset = 0
            owner.hostView.applyPresentation(presentation)
        }
        owner.updateViewportTransform(owner.hostView.viewportTransform, isManualScaleActive: false)
    }

    func panToVerticalBottomIfNeeded() {
        guard let owner else { return }
        let tf = owner.hostView.viewportTransform
        guard tf.canPanVertically, abs(tf.panOffset.y - tf.maxPanOffset.y) > 0.5 else { return }
        applyViewportTransformUpdate(
            manualViewportScale: presentation.transform.manualViewportScale,
            panOffset: TerminalPoint(x: tf.panOffset.x, y: tf.maxPanOffset.y),
            owner: owner
        )
    }

    func applyViewportTransformUpdate(
        manualViewportScale: Double?,
        panOffset: TerminalPoint,
        owner: MobileTerminalSessionController
    ) {
        let normalizedScale = MobileTerminalViewportGeometry.normalizeManualViewportScale(
            manualViewportScale,
            fontPointSize: Double(owner.effectiveFontSize)
        )
        let safePan = TerminalPoint(
            x: panOffset.x.isFinite ? max(0, panOffset.x) : 0,
            y: panOffset.y.isFinite ? max(0, panOffset.y) : 0
        )
        if presentation.transform.manualViewportScale != normalizedScale
            || presentation.transform.panOffset != safePan {
            transformRevision &+= 1
            presentation.transform.transformRevision = transformRevision
            presentation.transform.manualViewportScale = normalizedScale
            presentation.transform.panOffset = safePan
            owner.hostView.applyPresentation(presentation)
        }
        owner.updateViewportTransform(
            owner.hostView.viewportTransform,
            isManualScaleActive: presentation.transform.manualViewportScale != nil
        )
    }

    func hostView(
        _ view: any MobileTerminalHostView,
        didChangePinchScale scale: Double,
        anchorPoint: TerminalPoint,
        phase: MobileTerminalGesturePhase
    ) {
        _ = view
        guard let owner else { return }
        switch phase {
        case .began:
            let currentTF = owner.hostView.viewportTransform
            let useViewportScale = !owner.state.isHistoryOnly && (
                currentTF.isScaled
                    || currentTF.canPan
                    || presentation.transform.manualViewportScale != nil
                    || !owner.state.canWrite
                    || owner.isShareCollabLocked
            )
            if useViewportScale {
                pinchSession = .viewportScale(
                    startManualScale: presentation.transform.manualViewportScale,
                    startEffectiveScale: currentTF.scale,
                    startPanOffset: currentTF.panOffset,
                    startGridAnchor: currentTF.viewToGrid(anchorPoint)
                )
            } else {
                pinchSession = .fontSize(
                    startEffectiveFontSize: owner.effectiveFontSize,
                    startTemporaryOffset: owner.temporaryFontSizeOffset
                )
            }

        case .changed:
            guard scale.isFinite, scale > 0 else { return }
            switch pinchSession {
            case .viewportScale(_, let startEffectiveScale, _, let startGridAnchor):
                let result = MobileTerminalViewportGeometry.anchoredPinch(
                    startEffectiveScale: startEffectiveScale,
                    startGridAnchor: startGridAnchor,
                    anchorPoint: anchorPoint,
                    pinchScale: scale,
                    fontPointSize: Double(owner.effectiveFontSize),
                    gridCols: owner.remoteGridSize.cols,
                    gridRows: owner.remoteGridSize.rows,
                    cellWidthPoints: currentLayoutSnapshot.cellMetrics.widthPoints,
                    cellHeightPoints: currentLayoutSnapshot.cellMetrics.heightPoints,
                    viewportBoundsPoints: currentLayoutSnapshot.viewportBoundsPoints,
                    contentInsets: presentation.transform.contentInsets,
                    minViewportScale: presentation.transform.minViewportScale
                )
                applyViewportTransformUpdate(
                    manualViewportScale: result.manualScale,
                    panOffset: result.transform.panOffset,
                    owner: owner
                )
            case .fontSize(let startEffectiveFontSize, _):
                owner.applyPinchTargetFontSize(
                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startEffectiveFontSize * CGFloat(scale))
                )
            case nil:
                let startFont = owner.effectiveFontSize
                pinchSession = .fontSize(
                    startEffectiveFontSize: startFont,
                    startTemporaryOffset: owner.temporaryFontSizeOffset
                )
                owner.applyPinchTargetFontSize(
                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startFont * CGFloat(scale))
                )
            }

        case .ended:
            let endedSession = pinchSession
            pinchSession = nil
            if case .fontSize = endedSession {
                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
            }

        case .cancelled:
            let cancelledSession = pinchSession
            pinchSession = nil
            switch cancelledSession {
            case .viewportScale(let startManualScale, _, let startPanOffset, _):
                applyViewportTransformUpdate(
                    manualViewportScale: startManualScale,
                    panOffset: startPanOffset,
                    owner: owner
                )
            case .fontSize(_, let startTemporaryOffset):
                owner.restoreTemporaryFontSizeOffset(startTemporaryOffset)
                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
            case nil:
                break
            }
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform) {
        _ = view
        owner?.updateViewportTransform(
            transform,
            isManualScaleActive: presentation.transform.manualViewportScale != nil
        )
    }

    func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint) {
        _ = view
        guard let owner else { return }
        let tf = owner.hostView.viewportTransform
        let clamped = TerminalPoint(
            x: tf.canPanHorizontally ? min(tf.maxPanOffset.x, max(0, panOffset.x)) : 0,
            y: tf.canPanVertically ? min(tf.maxPanOffset.y, max(0, panOffset.y)) : 0
        )
        applyViewportTransformUpdate(
            manualViewportScale: presentation.transform.manualViewportScale,
            panOffset: clamped,
            owner: owner
        )
    }

    func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView) {
        _ = view
        resetViewportZoom()
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool) {
        _ = view
        owner?.updateTwoFingerViewportPanActive(isActive)
    }
}
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+HardwareKeyboard.swift:116:    @objc private func hwEsc() { sendSpecialKey(.esc) }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+HardwareKeyboard.swift:117:    @objc private func hwTab() { sendSpecialKey(.tab) }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+HardwareKeyboard.swift:122:    @objc private func hwShiftReturn() { sendSpecialKey(.shiftEnter) }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:176:            clearPendingRevealAfterInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:121:            requestInsertionPointRevealForUserInput(expectsRemoteCursorMove: false)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:262:        requestInsertionPointRevealForUserInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:290:        requestInsertionPointRevealForUserInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:320:    public func sendSpecialKey(_ key: SpecialKey) {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:322:        requestInsertionPointRevealForUserInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:377:        if revealCursor { requestInsertionPointRevealForUserInput() }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:86:    public func resetViewportZoom() {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:88:        clearPendingRevealAfterInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:94:        requestInsertionPointRevealForUserInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:139:    func requestInsertionPointRevealForUserInput(expectsRemoteCursorMove: Bool = true) {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:148:    func clearPendingRevealAfterInput() {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:194:                    clearPendingRevealAfterInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:205:        clearPendingRevealAfterInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:291:            clearPendingRevealAfterInput()
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:344:            clearPendingRevealAfterInput()
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:123:        clearPendingClipboardCopy()
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:138:    func clearPendingClipboardCopy() {
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:392:            clearPendingClipboardCopy()
App/iOS/MobileTerminalSessionController.swift:334:        clearPendingClipboardCopy()
App/iOS/MobileTerminalSessionController.swift:353:            clearPendingClipboardCopy()
App/iOS/MobileTerminalSessionController.swift:375:        clearPendingClipboardCopy()
App/iOS/MobileTerminalSessionController.swift:399:        if isManualViewportScaleActive { hostView.resetViewportZoom() }
App/iOS/MobileTerminalSessionController.swift:404:    public func resetViewportZoom() {
App/iOS/MobileTerminalSessionController.swift:405:        hostView.resetViewportZoom()
23://    - `rowOriginYPixels(viewportRow) = Float(Double(drawableSize.height) - rowBottomPoints(viewportRow) * scale)`
28://    - `RowTransform.rowOffset = SIMD2<Float>(rowOriginXPixels, rowOriginYPixels(viewportRow))`.
249:    public func cellRectPoints(viewportRow: Int, column: Int, columnSpan: Int = 1) -> TerminalRect {
265:    public func rowOriginYPixels(viewportRow: Int) -> Float {
363:    public var rowOriginYPixels: Float
372:        rowOriginYPixels: Float = 0,
379:        self.rowOriginYPixels = rowOriginYPixels
394:            rowOriginYPixels: layout.rowOriginYPixels(viewportRow: viewportRow),
419:        let y0 = rowOriginYPixels
420:        let y1 = rowOriginYPixels + Float(layout.cellMetrics.heightPixels.rounded())
434:    public func gridCellRectPoints(
455:    public func cellRectPoints(
461:        let gridRect = gridCellRectPoints(column: column, columnSpan: columnSpan, layout: layout)
472:        let pxY0 = Double(rowOriginYPixels)

hook: PostToolUse
hook: PostToolUse Completed
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-4GB7wv/checkout'...
fatal: early EOF
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; files=$(/Applications/Xcode.app/Contents/Developer/usr/bin/git ls-files -mo --exclude-standard -- App Packages | grep '"'\\.swift"'$'"'); wc -l "'${(f)files}; grep -nHE '"'Task\\.(yield|sleep)|try\\?|catch *\\{' "'${(f)files}; head -10 .build/test-all/latest/summary.txt; grep -hE '"'testCrossLayoutHeight|TERM-size-C #' .build/test-all/latest/logs/*swiftterm* .build/test-all/latest/logs/*ios-tests* | tail -15; sed -n '43,51p' .agents/skills/apple-design/SKILL.md; tail -155 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
     280 App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift
     102 App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift
     465 App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
     449 App/iOS/Testing/MobileTerminalViewportScalingTests.swift
     410 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
     345 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift
     445 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift
     496 App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
     473 App/iOS/MobileTerminalSessionController.swift
     425 App/iOS/Terminal/MobileFullScreenTerminalView.swift
     390 App/iOS/Terminal/MobileTerminalSessionContracts.swift
     464 App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift
     420 App/iOS/Terminal/TerminalSessionPage.swift
     420 App/iOS/Terminal/TerminalSessionStateControls.swift
     411 App/iOS/Terminal/TerminalSessionStatePresentation.swift
     356 App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift
     388 App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift
     418 App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
     377 App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
     424 App/iOS/Testing/MobileTerminalSessionControllerTests.swift
     355 Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
     487 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift
      98 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+Accessibility.swift
     226 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ScrollPhysics.swift
     296 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift
     418 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift
     469 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift
     485 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
     457 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
     483 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
   11732 total
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:33:            } catch {
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:327:        let revealedCaret = try XCTUnwrap(revealed.presentedSnapshot.preeditGeometry?.insertionCaretRect)
App/iOS/Terminal/MobileFullScreenTerminalView.swift:168:                                catch { presentationState.showTransientFeedback(TerminalStore.managementError(error), for: id) }
App/iOS/Terminal/TerminalSessionPage.swift:412:                try await Task.sleep(for: .milliseconds(800))
App/iOS/Terminal/TerminalSessionPage.swift:413:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:87:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:100:            } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift:368:        } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests.swift:43:            } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:277:        } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:290:        } catch {
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift:299:        let preeditReady = await waitForDisplayFrame(driving: thread) { view.presentedSnapshot?.preeditGeometry?.text == "nihao" }
# AirTTY test-all summary
运行目录: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710/.build/test-all/20261226-004545-78364
命令: ./scripts/test-all.sh --only standards,swift,ios
开始: 2026-12-26 00:45:45    结束: 2026-12-26 00:48:33    总耗时: 2m48s
选择: 分步 --only standards,swift,ios
轨道: direct — Official Website Direct Developer ID (Default, SSHMON_MAS_BUILD=NO)
构建配置: macOS: Debug, SSHMON_MAS_BUILD=NO, CODE_SIGNING_ALLOWED=NO, ONLY_ACTIVE_ARCH=YES, destination platform=macOS; iOS: Debug, generic/platform=iOS Simulator; Go: GOFLAGS=-mod=readonly, race packages ./ptyhost/... ./connsvc/... ./netd/... ./conn/... ./sshcore/...
工具链: go version go1.25.14 darwin/arm64; Xcode 27.2 Build version 27B52 ; swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)

结论: PARTIAL
Test Case '-[SwiftTermTests.MobileTerminalViewportGeometryTests testCrossLayoutHeightShrinkDECDWLFontChangeAndLogicalAnchorMovement]' started.
Test Case '-[SwiftTermTests.MobileTerminalViewportGeometryTests testCrossLayoutHeightShrinkDECDWLFontChangeAndLogicalAnchorMovement]' passed (0.033 seconds).
### Always load

`accessibility.md`, `layout.md`, `typography.md`, `color.md`, plus `designing-for-ios.md` or
`designing-for-macos.md` (or both) for the platform in front of you. Unless the app is SwiftUI,
UIKit, or AppKit, also load `references/cross-platform.md` to translate Apple's terms for it.

### Load by what is on screen

| The design shows | Load |
    private func resetMultitouchOwnershipIfIdle() {
        if !isPinchGestureActive && !isTwoFingerViewportPanActive {
            pinchClaimedActiveMultitouch = false
        }
    }

    // MARK: - Dedicated Two-Finger Pan & Pinch Zoom Handlers (Single Ownership, Zero Rebound)

    @objc func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        guard let phase = gesturePhase(from: gesture.state) else { return }
        let livePinchScale: Double = {
            guard let pinch = pinchGesture,
                  pinch.state == .began || pinch.state == .changed else { return 1.0 }
            return Double(pinch.scale)
        }()
        let consumed = handleTwoFingerPanStep(
            translation: gesture.translation(in: self),
            velocity: gesture.velocity(in: self),
            pinchScale: livePinchScale,
            phase: phase
        )
        if consumed { gesture.setTranslation(.zero, in: self) }
    }

    @discardableResult
    public func handleTwoFingerPanStep(
        translation: CGPoint,
        velocity: CGPoint,
        pinchScale: Double,
        phase: MobileTerminalGesturePhase
    ) -> Bool {
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            clearPendingRevealAfterInput()
            isTwoFingerViewportPanActive = true
            notifyTwoFingerViewportPanActive(true)
            syncInteractiveGestureActiveState()
            return false

        case .changed:
            if MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale) {
                pinchClaimedActiveMultitouch = true
                return true
            }
            if pinchClaimedActiveMultitouch {
                return true
            }
            _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
            return true

        case .ended:
            let suppressedByPinch = pinchClaimedActiveMultitouch
                || MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale)
            isTwoFingerViewportPanActive = false
            notifyTwoFingerViewportPanActive(false)
            resetMultitouchOwnershipIfIdle()
            if !suppressedByPinch && hypot(velocity.x, velocity.y) > 45.0 {
                startKineticViewportPan(initialVelocityPointsPerSec: velocity)
            }
            syncInteractiveGestureActiveState()
            return false

        case .cancelled:
            isTwoFingerViewportPanActive = false
            notifyTwoFingerViewportPanActive(false)
            resetMultitouchOwnershipIfIdle()
            syncInteractiveGestureActiveState()
            return false
        }
    }

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let phase = gesturePhase(from: gesture.state) else { return }
        handlePinchStep(scale: Double(gesture.scale), location: gesture.location(in: self), phase: phase)
    }

    public func handlePinchStep(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
        dispatchPinch(scale: scale, location: location, phase: phase)
    }

    func dispatchPinch(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
        let viewPoint = TerminalPoint(x: Double(location.x), y: Double(location.y))
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            clearPendingRevealAfterInput()
            isPinchGestureActive = true
            isViewportScalePinchActive = shouldUseViewportScalePinch
            syncInteractiveGestureActiveState()
            if isViewportScalePinchActive {
                pinchAnchorHit = nil
                pinchFallbackAnchorPoint = viewPoint
            } else if let hit = hitTestPresentedSnapshot(at: location) {
                pinchAnchorHit = hit
                pinchFallbackAnchorPoint = centerPoint(of: hit.cellRect)
            } else {
                pinchAnchorHit = nil
                pinchFallbackAnchorPoint = viewPoint
            }
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)

        case .changed:
            if MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: scale) {
                pinchClaimedActiveMultitouch = true
            }
            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)

        case .ended, .cancelled:
            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
            pinchAnchorHit = nil
            isViewportScalePinchActive = false
            isPinchGestureActive = false
            resetMultitouchOwnershipIfIdle()
            syncInteractiveGestureActiveState()
        }
    }

    func gesturePhase(from state: UIGestureRecognizer.State) -> MobileTerminalGesturePhase? {
        switch state {
        case .began: return .began
        case .changed: return .changed
        case .ended: return .ended
        case .cancelled, .failed: return .cancelled
        default: return nil
        }
    }

    private func resolveCurrentPinchAnchorPoint(fallbackLocation: CGPoint) -> TerminalPoint {
        if let anchorHit = pinchAnchorHit,
           let snapshot = presentedSnapshot,
           let liveLine = snapshot.line(forHistoryRow: anchorHit.historyRow) {
            let rect = liveLine.cellRectPoints(
                column: anchorHit.column, columnSpan: anchorHit.columnSpan, layout: snapshot.layout
            )
            return centerPoint(of: rect)
        }
        if pinchAnchorHit != nil { return pinchFallbackAnchorPoint }
        return TerminalPoint(x: Double(fallbackLocation.x), y: Double(fallbackLocation.y))
    }

    private func centerPoint(of rect: TerminalRect) -> TerminalPoint {
        TerminalPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.5)
    }
}

final class WeakMobileViewBox: @unchecked Sendable {
    @MainActor weak var view: MobileTerminalView?
    @MainActor init(view: MobileTerminalView) { self.view = view }
}
#endif

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; g=/Applications/Xcode.app/Contents/Developer/usr/bin/git; $g diff --check; $g show HEAD:App/iOS/Terminal/TerminalSessionPage.swift | grep -n Task.sleep; $g diff -U0 | grep '"'"'^+'"' | grep -E 'func |gesture|Gesture|observer|simulator|reveal|Writable|pinchSession' ; grep -n -A14 'Simultaneously' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView*.swift; grep -n -A1 'catch {' "'${(f)"$($g ls-files -mo --exclude-standard -- App Packages | grep '"'\\.swift"'$'"')\"}; head -4 .agents/skills/apple-design/references/hig/{accessibility,layout,typography,color,designing-for-ios,gestures,buttons,scroll-views}.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 2ms:
411:                try await Task.sleep(for: .milliseconds(800))
+                self.bridge.revealInsertionPointAfterConfirmedInput()
+                bridge.revealInsertionPointAfterConfirmedInput()
+    func updateViewportTransform(_ transform: TerminalViewportTransform, isManualScaleActive: Bool) {
+    func updateTwoFingerViewportPanActive(_ isActive: Bool) {
+    public func resetViewportZoom() {
+    public func shouldAllowOuterHorizontalPaging(translationX: CGFloat, velocityX: CGFloat) -> Bool {
+    /// - Unique implementer: `06C-B`. Core API: none (gesture arbitration projection).
+    func resetViewportZoom()
+    func shouldAllowOuterHorizontalPaging(translationX: CGFloat, velocityX: CGFloat) -> Bool
+    var pinchSession: PinchSession?
+    func performTakeoverAction() {
+    func performResetViewportZoomAction() {
+        func resetViewportZoom() { resetViewportZoomCallCount += 1; isManualViewportScaleActive = false; viewportTransform = .identity }
+        func shouldAllowOuterHorizontalPaging(translationX: CGFloat, velocityX: CGFloat) -> Bool {
+        func resetViewportZoom() { resetViewportZoomCallCount += 1; isManualViewportScaleActive = false; viewportTransform = .identity }
+        func shouldAllowOuterHorizontalPaging(translationX: CGFloat, velocityX: CGFloat) -> Bool {
+        func resetViewportZoom() {
+        private let revealTracker = RevealTracker()
+        var revealInsertionPointCount: Int { revealTracker.count }
+        func revealInsertionPointAfterAcceptedInput() {
+            revealTracker.count += 1
+        func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
+        let out = storage.withLock { box -> (eligible: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, published: TerminalPresentedSnapshot?, observer: (@Sendable (TerminalPresentedSnapshot) -> Void)?) in
+            if let published = out.published { out.observer?(published) }
+    func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform)
+    func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint)
+    func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView)
+    /// Reports entry/exit of the dedicated two-finger viewport pan gesture for outer paging arbitration.
+    func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool)
+    func resetViewportZoom()
+    /// one-shot post-presentation reveal if the remote cursor moves outside the visible clip rect.
+    func revealInsertionPointAfterAcceptedInput()
+    func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool
+    func startKineticViewportPan(initialVelocityPointsPerSec velocity: CGPoint) {
+        syncInteractiveGestureActiveState()
+    func updateSelectionEdgeAutoScroll(
+    func applyHandleLayout(_ layout: MobileTerminalViewportGeometry.SelectionHandleLayout) {
+        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
+        addGestureRecognizer(twoFingerPan)
+        twoFingerPanGesture = twoFingerPan
+        pinchGesture = pinch
+        if gestureRecognizer === twoFingerPanGesture {
+        if gestureRecognizer === canvasPanGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer {
+    public func gestureRecognizer(
+        _ gestureRecognizer: UIGestureRecognizer,
+        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
+        (gestureRecognizer === twoFingerPanGesture && otherGestureRecognizer === pinchGesture)
+            || (gestureRecognizer === pinchGesture && otherGestureRecognizer === twoFingerPanGesture)
+        guard let phase = gesturePhase(from: gesture.state) else { return }
+            translation: gesture.translation(in: self),
+            velocity: gesture.velocity(in: self),
+            location: gesture.location(in: self),
+        if consumed { gesture.setTranslation(.zero, in: self) }
+    public func handleCanvasPanStep(
+        phase: MobileTerminalGesturePhase
+        guard interactionContext.isWritable, !interactionContext.isHistoryOnly else { return }
+            // Scroll-generated alternate-screen navigation must NOT trigger keyboard cursor reveal
+            for _ in 0..<count { emitKey(TerminalKeyEvent(key: .functional(key)), revealCursor: false) }
+    func emitKey(_ event: TerminalKeyEvent, revealCursor: Bool = true) {
+        if revealCursor { requestInsertionPointRevealForUserInput() }
+    var isPinchGestureActive: Bool = false
+    var revealBaselineAnchor: TerminalInputAnchor?
+    var revealBaselineSceneRevision: UInt64?
+    weak var twoFingerPanGesture: UIPanGestureRecognizer?
+    weak var pinchGesture: UIPinchGestureRecognizer?
+        func resetViewportZoom() {
+        func revealInsertionPointAfterAcceptedInput() {}
+        func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
+        func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform) {
+        func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint) {
+        func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView) {
+        func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool) {
+        func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform) { viewportTransforms.append(transform) }
+        func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint) { viewportPanRequests.append(panOffset) }
+        func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView) { resetViewportZoomRequests += 1 }
+        func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool) { twoFingerPanTransitions.append(isActive) }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:75:        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-76-    ) -> Bool {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-77-        (gestureRecognizer === twoFingerPanGesture && otherGestureRecognizer === pinchGesture)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-78-            || (gestureRecognizer === pinchGesture && otherGestureRecognizer === twoFingerPanGesture)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-79-    }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-80-
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-81-    public func gestureRecognizer(
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-82-        _ gestureRecognizer: UIGestureRecognizer,
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-83-        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-84-    ) -> Bool {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-85-        let ownsTerminalTouch = (gestureRecognizer.view === self)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-86-            || (gestureRecognizer.view === startSelectionHandle)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-87-            || (gestureRecognizer.view === endSelectionHandle)
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-88-        guard ownsTerminalTouch else { return false }
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift-89-        if let otherView = otherGestureRecognizer.view,
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:33:            } catch {
App/iOS/Testing/MobileTerminalViewportScalingTests.swift-34-                assertionFailure("Unconditional frame wait cannot throw: \(error)")
--
App/iOS/Terminal/MobileFullScreenTerminalView.swift:168:                                catch { presentationState.showTransientFeedback(TerminalStore.managementError(error), for: id) }
App/iOS/Terminal/MobileFullScreenTerminalView.swift-169-                            }
--
App/iOS/Terminal/TerminalSessionPage.swift:413:            } catch {
App/iOS/Terminal/TerminalSessionPage.swift-414-                return
--
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:87:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift-88-                failures.append("\(name)\t\(error)")
--
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:100:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift-101-                failures.append("\(name)\t\(error)")
--
App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift:368:        } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift-369-            assertionFailure("Failed to remove temporary test directory \(dir.path): \(error)")
--
App/iOS/Testing/MobileTerminalSessionControllerTests.swift:43:            } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests.swift-44-                failures.append("\(name)\t\(error)")
--
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:277:        } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift-278-            assertionFailure("NSDataDetector link creation failed unexpectedly: \(error)")
--
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:290:        } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift-291-            assertionFailure("Localhost URL regex failed unexpectedly: \(error)")
==> .agents/skills/apple-design/references/hig/accessibility.md <==
# Accessibility

> Source: <https://developer.apple.com/design/human-interface-guidelines/accessibility>
> Section: Foundations

==> .agents/skills/apple-design/references/hig/layout.md <==
# Layout

> Source: <https://developer.apple.com/design/human-interface-guidelines/layout>
> Section: Foundations

==> .agents/skills/apple-design/references/hig/typography.md <==
# Typography

> Source: <https://developer.apple.com/design/human-interface-guidelines/typography>
> Section: Foundations

==> .agents/skills/apple-design/references/hig/color.md <==
# Color

> Source: <https://developer.apple.com/design/human-interface-guidelines/color>
> Section: Foundations

==> .agents/skills/apple-design/references/hig/designing-for-ios.md <==
# Designing for iOS

> Source: <https://developer.apple.com/design/human-interface-guidelines/designing-for-ios>
> Section: Getting started

==> .agents/skills/apple-design/references/hig/gestures.md <==
# Gestures

> Source: <https://developer.apple.com/design/human-interface-guidelines/gestures>
> Section: Inputs

==> .agents/skills/apple-design/references/hig/buttons.md <==
# Buttons

> Source: <https://developer.apple.com/design/human-interface-guidelines/buttons>
> Section: Components › Menus and actions

==> .agents/skills/apple-design/references/hig/scroll-views.md <==
# Scroll views

> Source: <https://developer.apple.com/design/human-interface-guidelines/scroll-views>
> Section: Components › Presentation

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; grep -n -A56 'func anchoredPinch' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift; grep -nE 'anchorPoint|startGridAnchor|applyViewportTransformUpdate|case .changed' App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift; grep -nE 'pinchClaimed|adjustViewportPanOffset|let anchor =|didChangePinchScale' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift; grep -nE 'handlePinchStep|handleTwoFingerPanStep' App/iOS/Testing/MobileTerminalViewportScalingTests*.swift | head -22; sed -n '235,272p' Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
96:    public static func anchoredPinch(
97-        startEffectiveScale: Double,
98-        startGridAnchor: TerminalPoint,
99-        anchorPoint: TerminalPoint,
100-        pinchScale: Double,
101-        fontPointSize: Double,
102-        gridCols: Int,
103-        gridRows: Int,
104-        cellWidthPoints: Double,
105-        cellHeightPoints: Double,
106-        viewportBoundsPoints: TerminalRect,
107-        contentInsets: TerminalEdgeInsets,
108-        minViewportScale: Double
109-    ) -> AnchoredPinchResult {
110-        let safeStart = min(1.0, max(1e-4, startEffectiveScale.isFinite ? startEffectiveScale : 1.0))
111-        let safePinch = (pinchScale.isFinite && pinchScale > 0) ? pinchScale : 1.0
112-        let floorScale = minManualViewportScale(forFontPointSize: fontPointSize)
113-        let targetScale = min(1.0, max(floorScale, safeStart * safePinch))
114-
115-        let ax = contentInsets.leading
116-        let ay = contentInsets.top
117-        let desiredPanX = ax + (startGridAnchor.x - ax) * targetScale - anchorPoint.x
118-        let desiredPanY = ay + (startGridAnchor.y - ay) * targetScale - anchorPoint.y
119-
120-        let transform = TerminalViewportTransform.compute(
121-            gridCols: gridCols,
122-            gridRows: gridRows,
123-            cellWidthPoints: cellWidthPoints,
124-            cellHeightPoints: cellHeightPoints,
125-            viewportBoundsPoints: viewportBoundsPoints,
126-            contentInsets: contentInsets,
127-            minViewportScale: minViewportScale,
128-            manualViewportScale: targetScale,
129-            requestedPanOffset: TerminalPoint(x: desiredPanX, y: desiredPanY)
130-        )
131-        return AnchoredPinchResult(manualScale: transform.scale, transform: transform)
132-    }
133-
134-    public static func shouldYieldTwoFingerPanToPinch(pinchScale: Double) -> Bool {
135-        pinchScale.isFinite && abs(pinchScale - 1.0) > pinchYieldScaleDelta
136-    }
137-
138-    /// Reports whether outer `TabView(.page)` horizontal paging may claim a horizontal drag:
139-    /// always `false` during two-finger pan or mid-canvas horizontal pan; `true` only when
140-    /// already at a horizontal edge and dragging outward past that edge.
141-    public static func shouldAllowOuterHorizontalPaging(
142-        transform: TerminalViewportTransform,
143-        isTwoFingerPanning: Bool,
144-        translationX: Double,
145-        velocityX: Double
146-    ) -> Bool {
147-        guard !isTwoFingerPanning, transform.canPanHorizontally else { return false }
148-        let dirX = abs(translationX) > 1.0 ? translationX : velocityX
149-        if dirX > 0 { return transform.panOffset.x <= 0.5 }
150-        if dirX < 0 { return transform.panOffset.x >= transform.maxPanOffset.x - 0.5 }
151-        return false
152-    }
118:        applyViewportTransformUpdate(
125:    func applyViewportTransformUpdate(
155:        anchorPoint: TerminalPoint,
175:                    startGridAnchor: currentTF.viewToGrid(anchorPoint)
184:        case .changed:
187:            case .viewportScale(_, let startEffectiveScale, _, let startGridAnchor):
190:                    startGridAnchor: startGridAnchor,
191:                    anchorPoint: anchorPoint,
202:                applyViewportTransformUpdate(
234:                applyViewportTransformUpdate(
264:        applyViewportTransformUpdate(
110:    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
177:            _ = adjustViewportPanOffset(deltaX: dx, deltaY: dy)
250:        pinchClaimedActiveMultitouch = false
258:            pinchClaimedActiveMultitouch = false
299:                pinchClaimedActiveMultitouch = true
302:            if pinchClaimedActiveMultitouch {
305:            _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
309:            let suppressedByPinch = pinchClaimedActiveMultitouch
358:            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
362:                pinchClaimedActiveMultitouch = true
364:            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
365:            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)
368:            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
369:            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:171:            tv.handlePinchStep(scale: 1.0, location: anchor, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:172:            tv.handlePinchStep(scale: 0.72, location: anchor, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:184:            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:192:            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .cancelled)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:202:            tv.handlePinchStep(scale: 1.0, location: anchor, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:203:            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:204:            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .ended)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:286:            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:291:            tv.handleTwoFingerPanStep(translation: CGPoint(x: -90, y: -35), velocity: .zero, pinchScale: 1.03, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:297:            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:298:            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:300:            tv.handleTwoFingerPanStep(translation: CGPoint(x: -40, y: -20), velocity: .zero, pinchScale: 0.85, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:304:            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .ended)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:308:            tv.handleTwoFingerPanStep(translation: CGPoint(x: -30, y: 0), velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:309:            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:316:            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:317:            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:318:            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .changed)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:320:            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 0.90, phase: .ended)
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:321:            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .ended)
            if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
        }
        return out.shouldWake
    }

    func handleNonScreenCompletion(_ event: TerminalGPUNonScreenCompletionEvent, diagnostics: TerminalRenderDiagnostics) {
        let id = event.token.submissionID
        let out = storage.withLock { box -> (eligible: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, published: TerminalPresentedSnapshot?, observer: (@Sendable (TerminalPresentedSnapshot) -> Void)?) in
            let (snapshot, presSp) = box.submissionRecords.takePresentation(id)
            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else { return (false, presSp, nil, nil, nil) }
            var newlyPublished: TerminalPresentedSnapshot?
            if event.succeeded {
                box.lastNonScreenSuccessID = max(box.lastNonScreenSuccessID, id)
                if event.kind == .simulator, let snapshot, event.token.sceneRevision >= box.publishedSceneRevision {
                    box.publishedSnapshot = snapshot; box.publishedSceneRevision = event.token.sceneRevision; newlyPublished = snapshot
                }
            }
            if var rec = box.submissionRecords[id] {
                rec.gpuCompleted = true; rec.gpuSucceeded = event.succeeded; rec.gpuErrorDescription = event.errorDescription
                rec.nonScreenCompletionKind = event.kind; rec.correlation.nonScreenCompletionKind = event.kind
                rec.correlation.presentedTime = 0
                rec.correlation.submittedTime = event.submittedTime ?? rec.correlation.submittedTime
                rec.correlation.gpuCompletedTime = event.gpuCompletedTime
                rec.correlation.gpuStartTime = event.gpuStartTime ?? rec.correlation.gpuStartTime
                rec.correlation.gpuEndTime = event.gpuEndTime ?? rec.correlation.gpuEndTime
                box.submissionRecords[id] = rec
            }
            return (true, presSp, box.submissionRecords[id], newlyPublished, newlyPublished != nil ? box.onPresentedSnapshot : nil)
        }
        if let sp = out.presSp { diagnostics.signposter.endInterval(.presented, sp.state) }
        if out.eligible {
            diagnostics.recordNonScreenCompletion(event: event)
            if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
            if let published = out.published { out.observer?(published) }
        }
    }

    @discardableResult

hook: PostToolUse
hook: PostToolUse Completed
codex
**Verdict: REQUEST_CHANGES**  
**P0: 0 | P1: 1 | P2: 0**

All three Round 3 findings are closed. One additional gesture-arbitration defect remains.

## Round 3 closure matrix

| Finding | Result | Verification |
|---|---|---|
| R3 P1 #1 — Cross-layout reveal | **Closed** | `MobileTerminalViewportGeometry.swift:290–300` rebuilds the line transform using current layout geometry and preserved render mode. Height-shrink and DECDWL regressions at `MobileTerminalViewportGeometryTests.swift:339–443` passed in the recorded run. |
| R3 P1 #2 — Cursor visibility | **Closed** | `MobileTerminalViewportGeometry.swift:254–263` excludes visibility from movement comparison. `MobileTerminalView+ViewportTransform.swift:181–198` preserves pending reveal through the hide frame. Step 6 at `MobileTerminalViewportScalingTests+UI.swift:253–280` exercises the requested sequence. |
| R3 P2 #3 — Exactly-once paste | **Closed** | `MobileTerminalSessionControllerTests+Doubles.swift:141–149` provides the observable counter. Step 9 at `MobileTerminalViewportScalingTests+UI.swift:341–375` asserts `0 → 0 → 0 → 0 → 0 → 1 → 1`, including two subsequent display ticks. |

## New P1 — Simultaneous subthreshold pinch and pan can double-apply translation

**Locations**

- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:73–78`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:297–305,360–365`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:115–118`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift:184–206`

Both recognizers are explicitly permitted to run simultaneously. Below the `0.08` threshold, the pan handler applies translation while the pinch handler also incorporates movement of the live centroid into its anchored transform.

**Concrete counterexample**

1. Start on an oversized grid with horizontal pan `100`, scale `0.7`, zero insets and pinch centroid `x = 200`.
2. Begin both recognizers.
3. Move the centroid left by `20 pt` while pinch scale reaches `1.03`.
4. Deliver pinch `.changed` first. Anchored geometry computes pan `129`.
5. Deliver pan `.changed` with translation `−20`. The threshold has not been crossed, so it increments pan to `149`.

The anchored target is `129`. Reversing callback order produces a different result. This creates a user-visible jump and violates deterministic gesture ownership.

Existing tests at `MobileTerminalViewportScalingTests.swift:286–309` exercise subthreshold pan before pinch begins, then a pinch beyond the threshold. They miss simultaneous subthreshold callbacks.

**Required correction:** Establish one owner for centroid translation throughout the shared gesture. Add deterministic tests covering both callback orders with a moving centroid below the threshold, followed by threshold crossing and cancellation.

## Hygiene

| Check | Result |
|---|---|
| HEAD | `ddd0b664` |
| Forbidden directories | PASS — no changes |
| Apple rendering scope | PASS — only approved `TerminalRenderSurfaceMailbox.swift` |
| Swift file sizes | PASS — 30 files, maximum 496 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Mailbox observer outside lock | PASS |
| Unwired hooks | Recorded PASS — 151 scanned, 139 wired, 12 allowlisted |
| Gesture ownership | **FAIL** — simultaneous translation writers |

One pre-existing `Task.sleep` remains at `TerminalSessionPage.swift:412`, confirmed present in HEAD.

The recorded `.build/test-all/20261226-004545-78364/summary.txt` reports passing SwiftTerm, iOS build and simulator checks, with overall **PARTIAL** status. I did not rerun tests or modify files during this read-only review.

**Approval condition:** Resolve the simultaneous subthreshold gesture ownership defect and demonstrate callback-order independence.
hook: Stop
hook: Stop Completed
tokens used
54,727
**Verdict: REQUEST_CHANGES**  
**P0: 0 | P1: 1 | P2: 0**

All three Round 3 findings are closed. One additional gesture-arbitration defect remains.

## Round 3 closure matrix

| Finding | Result | Verification |
|---|---|---|
| R3 P1 #1 — Cross-layout reveal | **Closed** | `MobileTerminalViewportGeometry.swift:290–300` rebuilds the line transform using current layout geometry and preserved render mode. Height-shrink and DECDWL regressions at `MobileTerminalViewportGeometryTests.swift:339–443` passed in the recorded run. |
| R3 P1 #2 — Cursor visibility | **Closed** | `MobileTerminalViewportGeometry.swift:254–263` excludes visibility from movement comparison. `MobileTerminalView+ViewportTransform.swift:181–198` preserves pending reveal through the hide frame. Step 6 at `MobileTerminalViewportScalingTests+UI.swift:253–280` exercises the requested sequence. |
| R3 P2 #3 — Exactly-once paste | **Closed** | `MobileTerminalSessionControllerTests+Doubles.swift:141–149` provides the observable counter. Step 9 at `MobileTerminalViewportScalingTests+UI.swift:341–375` asserts `0 → 0 → 0 → 0 → 0 → 1 → 1`, including two subsequent display ticks. |

## New P1 — Simultaneous subthreshold pinch and pan can double-apply translation

**Locations**

- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:73–78`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:297–305,360–365`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:115–118`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift:184–206`

Both recognizers are explicitly permitted to run simultaneously. Below the `0.08` threshold, the pan handler applies translation while the pinch handler also incorporates movement of the live centroid into its anchored transform.

**Concrete counterexample**

1. Start on an oversized grid with horizontal pan `100`, scale `0.7`, zero insets and pinch centroid `x = 200`.
2. Begin both recognizers.
3. Move the centroid left by `20 pt` while pinch scale reaches `1.03`.
4. Deliver pinch `.changed` first. Anchored geometry computes pan `129`.
5. Deliver pan `.changed` with translation `−20`. The threshold has not been crossed, so it increments pan to `149`.

The anchored target is `129`. Reversing callback order produces a different result. This creates a user-visible jump and violates deterministic gesture ownership.

Existing tests at `MobileTerminalViewportScalingTests.swift:286–309` exercise subthreshold pan before pinch begins, then a pinch beyond the threshold. They miss simultaneous subthreshold callbacks.

**Required correction:** Establish one owner for centroid translation throughout the shared gesture. Add deterministic tests covering both callback orders with a moving centroid below the threshold, followed by threshold crossing and cancellation.

## Hygiene

| Check | Result |
|---|---|
| HEAD | `ddd0b664` |
| Forbidden directories | PASS — no changes |
| Apple rendering scope | PASS — only approved `TerminalRenderSurfaceMailbox.swift` |
| Swift file sizes | PASS — 30 files, maximum 496 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Mailbox observer outside lock | PASS |
| Unwired hooks | Recorded PASS — 151 scanned, 139 wired, 12 allowlisted |
| Gesture ownership | **FAIL** — simultaneous translation writers |

One pre-existing `Task.sleep` remains at `TerminalSessionPage.swift:412`, confirmed present in HEAD.

The recorded `.build/test-all/20261226-004545-78364/summary.txt` reports passing SwiftTerm, iOS build and simulator checks, with overall **PARTIAL** status. I did not rerun tests or modify files during this read-only review.

**Approval condition:** Resolve the simultaneous subthreshold gesture ownership defect and demonstrate callback-order independence.
