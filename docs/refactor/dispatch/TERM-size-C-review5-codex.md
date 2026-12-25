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
session id: 01a2ae24-6bdf-70b3-a32d-59b18c544c9d
--------
user
You are performing a strict, read-only adversarial code review (Round 5 — final closure verification) of **TERM-size-C** in the current working tree (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710`, HEAD `ddd0b664`, uncommitted TERM-size-C changes).

Do NOT modify any files. Only read files and run read-only git/grep/wc commands.

### Authoritative context
1. Read `docs/refactor/dispatch/TERM-size-C-review4-codex.last.md` (Round 4 verdict: `REQUEST_CHANGES`, `P0: 0 | P1: 1 | P2: 0`; all Round 3 findings closed, single remaining P1 on simultaneous subthreshold pinch + two-finger pan double-applying translation).
2. Authoritative spec: `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, `.agents/skills/apple-design/SKILL.md`, and Coordinator #44 scope approval.

### Round 4 P1 fix to verify rigorously (try to break it with counterexamples!)
1. **Single-owner `MultitouchViewportOwner` state machine**:
   - Inspect `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift` (`enum MultitouchViewportOwner { case none, twoFingerPan, pinch }`, `multitouchOwner`, `hasForwardedPinchToBridge`) and `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift` (`handleTwoFingerPanStep`, `dispatchPinch`, `resetMultitouchOwnershipIfIdle`, `resetTransientSelectionInteraction`).
   - Verify:
     - On pannable viewports (`isViewportScalePinchActive && viewportTransform.canPan`), `twoFingerPan` is the sole owner of translation while `|scale - 1| <= 0.08` — `pinch` neither mutates `panOffset`/`manualViewportScale` nor forwards `.began`/`.changed`/`.cancelled` to the bridge until it crosses `0.08`.
     - On non-pannable viewports (`!viewportTransform.canPan`) or font-size pinches (`!isViewportScalePinchActive`), `pinch` claims `.pinch` immediately on `.began` with zero deadzone.
     - Once `|scale - 1| > 0.08` is crossed (from either recognizer's callback first), `multitouchOwner` latches `.pinch` until BOTH recognizers finish, `twoFingerPan` yields and suppresses end inertia, and `pinch` becomes the sole owner of scale + centroid-anchored translation.
     - Cancellation after crossing `0.08` restores the exact pre-pinch state (`subTF`); cancellation before crossing `0.08` preserves the subthreshold two-finger pan without snap-back.
     - Both `.began` and `.changed` callback orders (`pinchFirst = false` vs `pinchFirst = true`) produce bit-for-bit identical states across subthreshold -> threshold crossing -> cancel.
2. **Deterministic regression test**:
   - Inspect `App/iOS/Testing/MobileTerminalViewportScalingTests.swift` (R4 P1 callback-order independence loop covering moving centroid `200 -> 180` below `0.08` at `scale = 1.03`, threshold crossing `180 -> 170` at `scale = 0.85`, and cancellation + fast `-600 pt/s` pan end across both orders).
3. **Final hygiene spot-check**:
   - Forbidden directories unchanged, Apple scope limited to approved `TerminalRenderSurfaceMailbox.swift`, all 30 Swift files `<= 500` lines, zero new `Task.yield()` / `Task.sleep` / `try?` / empty `catch`, `git diff --check` clean, and latest `.build/test-all/<ts>/summary.txt` green.

### Output format
- Start with `**Verdict: APPROVE**` or `**Verdict: REQUEST_CHANGES**` and `**P0: X | P1: Y | P2: Z**`.
- Include Round 4 closure confirmation, any counterexample with exact `file:line` (if any), and concise hygiene table.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll use the Apple design skill for the interaction review, trace both callback orders, and check the working tree and saved test results using read-only commands.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "git rev-parse --short HEAD; if test -d .codegraph; then echo indexed; fi; grep -n '"'^#'"' docs/refactor/PLAN.md; grep -n '"'^#'"' docs/refactor/TASKS.md | head; cat docs/refactor/dispatch/TERM-size-C-review4-codex.last.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 2249ms:
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-8UM5Psex' (errno=Operation not permitted)
2026-12-26 00:59:21.713 xcodebuild[97314:119683982]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:59:21.922 xcodebuild[97314:119683980] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-HDul0sQr' (errno=Operation not permitted)
2026-12-26 00:59:22.508 xcodebuild[97320:119684069]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 00:59:22.631 xcodebuild[97320:119684068] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
ddd0b664
1:# AirTTY（原 SSH Mon）分层重构方案：连接 → 终端 → Agent CLI → Bots/编排 → 页面
8:## 0. 背景（为什么重构）
20:### 已锁定决策（用户确认）
32:## 0.1 分层与职责边界（全项目审阅后补，用户 2026-12-12 同意）
65:## 1. 执行总则（所有阶段适用）
86:## 2. 审查门（Claude 负责）
94:## 3. 执行分工与协作流程
110:## 4. 功能总表（用户视角，每阶段验收以此为准）
124:## 5. 页面与操作设计规范（第 4、5 阶段强制执行，第 2 阶段终端视觉同样适用）
126:### 5.1 依据与工具
130:### 5.2 「灵魂」：AirTTY 的设计主张（每个页面都要体现）
139:### 5.3 页面产出流程（每个页面/主要流程）
146:### 5.4 信息架构定稿（第 4 阶段页面依此实现，第 5 阶段打磨）
158:## 阶段 0 · 冻结与基线（约 2–3 天）
171:## 阶段 1 · 连接层：内网 / 外网 / Mesh / 绕过 TUN（约 3–4 周）
173:### 目标架构
192:### 1.1 唯一路由模型（先提交，过接口审查）
197:### 1.2 统一规划与拨号（`mesh/conn`）
203:### 1.3 TUN 绕过（只改结构，不改原则）
210:### 1.4 信任、认证、生命周期各收敛为一份
216:### 1.5 Swift 侧收敛
221:### 验证
228:## 阶段 2 · 终端层：会话、渲染、滚动（约 3–4 周）
230:### 目标架构
242:### 2.1 会话统一
250:### 2.2 解析与渲染
256:### 2.3 滚动
261:### 2.4 「断线无感」= 用户不用猜（P2-07 与第 5 阶段落实）
273:### 验收门（2026-12-12 全项目审阅后拆分）
278:### 验证
286:## 阶段 3 · Agent CLI 适配层：5 个引擎一等支持（约 3–4 周）
288:### 目标架构
307:### 3.0 契约前置与执行顺序（2026-12-12 全项目审阅后补）
316:### 3.1 启动路径收敛为两种，且都经过 SessionManager
322:### 3.2 远端主机 Agent
326:### 3.3 唯一审批链（含手机）
331:### 3.4 配额与续跑
343:### 验证
350:## 阶段 4 · Bots 与编排 + 操作页面（对标 Orca，约 5–6 周）
352:### 4.00 里程碑与顺序（2026-12-12 全项目审阅后调整）
360:### 4.0 删除半成品（在 P4-01 契约之后）
363:### 4.1 核心领域模型（Go netd 持有，SQLite；先过接口审查）
379:### 4.2 对标 Orca 的功能清单（独立实现；如复用 Orca 代码须保留其 MIT 版权声明）
387:### 4.3 操作页面（本阶段内完成，按第 5 节流程：说明 → 原型 → 设计审查 → 实现 → 截图；第 5 阶段只做全局打磨）
392:### 验证
398:## 阶段 5 · 整体页面调整（约 2–3 周）
408:### 验证
413:## 关键文件索引（执行方起点）
420:## 端到端总验收（第 5 阶段后）
424:## 故障验收矩阵（跨阶段持续回归，2026-12-12 全项目审阅后补）
1:# AirTTY 重构 · 全部任务清单（执行顺序）
22:## 总表
93:## 阶段 1 · 连接
99:## 阶段 2 · 终端（规格：PLAN.md 阶段 2）
103:### P2-00 · 终端层接口契约（Claude）
106:### P2-01 · netd 托管 PTY（Codex）
113:### P2-02 · TerminalSessionCore（agy）
119:### P2-03 · 解析移出主线程（agy，SwiftTerm 分叉）
123:### P2-04 · 共享行模型 + Metal（agy）
126:### P2-05 · macOS 会话迁移（agy）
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
hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "grep -nE '三、|"'^#|TERM-size-C|44|pinch'"' /tmp/airtty-term-size-bc-final-specs.md; grep -nE '"'^#|手势|500'"' docs/refactor/cards/AGY-CODE-RULES.md .agents/skills/apple-design/SKILL.md AGENTS.md | head -55; grep -nE 'multitouch|Pinch|Pan|pinch' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift; cat -n Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift | tail -215" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
1:# AirTTY 冻结任务卡规格：TERM-size-B & TERM-size-C
5:- **执行顺序**：严格串行 **`TERM-size-A (Rework 1 审查通过)` → `TERM-size-B` → `TERM-size-C`**
12:## 一、四项核心所有权不变量（零影子状态）
31:## 二、任务卡 TERM-size-B：Swift Connection + Core + SwiftTerm + Mac 视图
33:### B.1 文件白名单
101:### B.2 确定性验收测试矩阵
116:## 三、任务卡 TERM-size-C：iOS 桥接 + MobileTerminalView 缩放/平移/手势/横幅
118:### C.1 文件白名单（含全部 6 个 iOS 协议实现者 + 真实分页所有者）
124:4. `MobileTerminalView+SelectionAndSearch.swift` — `.tuiMouseDrag` 与远端滚轮严格要求 `interactionContext.isWritable`（只读旁观者永走本地 1 指平移）；新增双指平移 `twoFingerPanGesture`（`min=2, max=2`，中止惯性不触发分页，`|pinch.scale - 1| > 0.08` 让位给捏合）；远端超视口/只读模式下捏合独占调节 `manualViewportScale`（`[5.0 / fontPt, 1.0]`，零重排、零远端 resize），锚点验收语义为「合法区间 `[0, maxPan]` 保持不动点、越界夹持最近合法 pan、完全适配归零左上对齐、取消恢复起始比例与 pan」；网格与本地匹配且可写无手动比例时沿用既有 `temporaryFontSizeOffset` 捏合；长按选区近边缘 auto-pan。
125:5. `MobileTerminalView+SearchAndText.swift` — 泪滴手柄高度与对齐改用已缩放 `startRect.height`/`endRect.height`（删未缩放 `cellMetrics.heightPoints`），保持 `>= 44×44 pt` 热区。
143:### C.2 确定性验收测试矩阵
147:4. 0.5x 缩放+平移下泪滴手柄高度匹配 `startRect.height`/`endRect.height` 且命中热区 `>= 44×44 pt`；`caretRect`/`firstRect`/`hitTest` 误差 `<= 1 pt`；输入时 `ensureInsertionPointVisible`。
152:## 四、待 Coordinator / 用户确认的产品决策项（不阻塞架构冻结）
155:2. **可写 TUI 鼠标模式本地平移手势**：Mac 采用「水平滚动 + `Option + 滚轮`」，iOS 采用「专用双指平移（`|pinchScale - 1| > 0.08` 让位给捏合）」，只读旁观者永远走本地滚动/平移。是否认可？
docs/refactor/cards/AGY-CODE-RULES.md:1:# agy 代码要求（每次派发必读）
docs/refactor/cards/AGY-CODE-RULES.md:5:## 0. 欢迎更好的做法
docs/refactor/cards/AGY-CODE-RULES.md:11:## 1. 先找所有者，再写代码
docs/refactor/cards/AGY-CODE-RULES.md:16:## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
docs/refactor/cards/AGY-CODE-RULES.md:25:## 3. 必须做到
docs/refactor/cards/AGY-CODE-RULES.md:28:- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
docs/refactor/cards/AGY-CODE-RULES.md:31:## 4. 报告必须包含
docs/refactor/cards/AGY-CODE-RULES.md:35:## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
docs/refactor/cards/AGY-CODE-RULES.md:41:## 不得擅自上传或下载大文件（用户 2026-12-22）
docs/refactor/cards/AGY-CODE-RULES.md:44:## 数据隔离（2026-12-24 起，硬性）
.agents/skills/apple-design/SKILL.md:7:# Apple Design Skill
.agents/skills/apple-design/SKILL.md:18:## The references
.agents/skills/apple-design/SKILL.md:43:### Always load
.agents/skills/apple-design/SKILL.md:49:### Load by what is on screen
.agents/skills/apple-design/SKILL.md:74:### Every page, by Apple's section
.agents/skills/apple-design/SKILL.md:98:## Apple's design principles
.agents/skills/apple-design/SKILL.md:121:## Review process
.agents/skills/apple-design/SKILL.md:123:### Step 1: Establish context
.agents/skills/apple-design/SKILL.md:148:### Step 2: Load references
.agents/skills/apple-design/SKILL.md:153:### Step 3: Audit through five lenses, in this order
.agents/skills/apple-design/SKILL.md:159:#### Lens 1: Accessibility (failures are Critical)
.agents/skills/apple-design/SKILL.md:175:#### Lens 2: Platform conventions (failures are usually High)
.agents/skills/apple-design/SKILL.md:209:#### Lens 3: Visual design and craft (findings are High or Medium)
.agents/skills/apple-design/SKILL.md:250:#### Lens 4: Interaction (findings are usually Medium)
.agents/skills/apple-design/SKILL.md:264:#### Lens 5: Content and writing (findings are usually Medium)
.agents/skills/apple-design/SKILL.md:278:### Step 4: Write the report
.agents/skills/apple-design/SKILL.md:281:## Design review: <name>
.agents/skills/apple-design/SKILL.md:283:### Summary
.agents/skills/apple-design/SKILL.md:287:### Critical
.agents/skills/apple-design/SKILL.md:293:### Improvements
.agents/skills/apple-design/SKILL.md:296:### Craft notes
.agents/skills/apple-design/SKILL.md:300:### What works
.agents/skills/apple-design/SKILL.md:303:### Platform notes
.agents/skills/apple-design/SKILL.md:329:## Specialized review modes
.agents/skills/apple-design/SKILL.md:382:## Design improvement mode
.agents/skills/apple-design/SKILL.md:413:## Working rules
AGENTS.md:1:# AirTTY 重构期 · AI 执行代理规则
AGENTS.md:5:## 角色与目录归属
AGENTS.md:15:## 必须遵守
AGENTS.md:25:## 设计与审查纪律（Claude 必读，派发设计/审查的代理同样适用）
AGENTS.md:38:## 测试命令
AGENTS.md:41:# 全量门禁（验收以此为准）：标准检查、Go vet/test/-race、SSHMonKit 与 SwiftTerm、
AGENTS.md:42:# 从源码构建 netd 夹具、macOS App 测试、iOS 构建、必跑真实进程用例
AGENTS.md:51:## 页面与交互设计（agy 必读，Codex 涉及 CLI 输出文案时也适用）
AGENTS.md:57:## 并行执行（提高效率）
92:    var viewportPanVelocityPointsPerSec: CGPoint = .zero
96:    var selectionEdgeAutoPanVelocityX: CGFloat = 0
99:    var isPinchGestureActive: Bool = false
101:    var isTwoFingerViewportPanActive: Bool = false
102:    var isTwoFingerViewportPanReported: Bool = false
103:    var multitouchOwner: MultitouchViewportOwner = .none
104:    var hasForwardedPinchToBridge: Bool = false
110:    weak var canvasPanGesture: UIPanGestureRecognizer?
111:    weak var twoFingerPanGesture: UIPanGestureRecognizer?
112:    weak var pinchGesture: UIPinchGestureRecognizer?
113:    var canvasPanMode: CanvasPanMode = .undecided
114:    var alternateScreenPanResidualPoints: CGFloat = 0
115:    var pinchAnchorHit: TerminalHitTestResult?
116:    var pinchFallbackAnchorPoint: TerminalPoint = .zero
117:    var isViewportScalePinchActive: Bool = false
119:    enum CanvasPanMode { case undecided, verticalScroll, viewportPan, horizontalSelection, tuiMouseDrag }
120:    enum MultitouchViewportOwner { case none, twoFingerPan, pinch }
199:            thread.detachPaneAsync(surfaceID: renderSurface.surfaceID, completion: nil)
298:                  canvasPanMode != .verticalScroll, abs(scrollVelocityPointsPerSec) < 1.0 {
327:        alternateScreenPanResidualPoints = 0
   218	        eventReceiver?.hostView(self, didChangeViewportTransform: next)
   219	    }
   220	
   221	    func notifyTwoFingerViewportPanActive(_ isActive: Bool) {
   222	        guard isActive != isTwoFingerViewportPanReported else { return }
   223	        isTwoFingerViewportPanReported = isActive
   224	        eventReceiver?.hostView(self, didChangeTwoFingerViewportPanActive: isActive)
   225	    }
   226	
   227	    func syncInteractiveGestureActiveState() {
   228	        let active = isTouchGestureActive
   229	            || isPinchGestureActive
   230	            || isTwoFingerViewportPanActive
   231	            || abs(scrollVelocityPointsPerSec) > 1.0
   232	            || hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y) > 1.0
   233	            || abs(selectionEdgeAutoScrollVelocity) > 1.0
   234	            || abs(selectionEdgeAutoPanVelocityX) > 1.0
   235	        guard active != isInteractiveGestureReported else { return }
   236	        isInteractiveGestureReported = active
   237	        eventReceiver?.hostView(self, didChangeInteractiveGestureActive: active)
   238	    }
   239	
   240	    func resetTransientSelectionInteraction() {
   241	        activeDragAnchorHit = nil
   242	        draggingHandleFixedHit = nil
   243	        draggingHandleIsStart = nil
   244	        pinchAnchorHit = nil
   245	        isViewportScalePinchActive = false
   246	        canvasPanMode = .undecided
   247	        isTouchGestureActive = false
   248	        isPinchGestureActive = false
   249	        isTwoFingerViewportPanActive = false
   250	        multitouchOwner = .none
   251	        hasForwardedPinchToBridge = false
   252	        notifyTwoFingerViewportPanActive(false)
   253	        dismissEditMenu()
   254	        syncInteractiveGestureActiveState()
   255	    }
   256	
   257	    private func resetMultitouchOwnershipIfIdle() {
   258	        if !isPinchGestureActive && !isTwoFingerViewportPanActive {
   259	            multitouchOwner = .none
   260	        }
   261	    }
   262	
   263	    // MARK: - Dedicated Two-Finger Pan & Pinch Zoom Handlers (Single Ownership, Zero Rebound)
   264	
   265	    @objc func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
   266	        guard let phase = gesturePhase(from: gesture.state) else { return }
   267	        let livePinchScale: Double = {
   268	            guard let pinch = pinchGesture,
   269	                  pinch.state == .began || pinch.state == .changed else { return 1.0 }
   270	            return Double(pinch.scale)
   271	        }()
   272	        let consumed = handleTwoFingerPanStep(
   273	            translation: gesture.translation(in: self),
   274	            velocity: gesture.velocity(in: self),
   275	            pinchScale: livePinchScale,
   276	            phase: phase
   277	        )
   278	        if consumed { gesture.setTranslation(.zero, in: self) }
   279	    }
   280	
   281	    @discardableResult
   282	    public func handleTwoFingerPanStep(
   283	        translation: CGPoint,
   284	        velocity: CGPoint,
   285	        pinchScale: Double,
   286	        phase: MobileTerminalGesturePhase
   287	    ) -> Bool {
   288	        switch phase {
   289	        case .began:
   290	            stopKineticScroll()
   291	            dismissEditMenu()
   292	            clearPendingRevealAfterInput()
   293	            isTwoFingerViewportPanActive = true
   294	            if multitouchOwner == .none {
   295	                multitouchOwner = .twoFingerPan
   296	            }
   297	            notifyTwoFingerViewportPanActive(true)
   298	            syncInteractiveGestureActiveState()
   299	            return false
   300	
   301	        case .changed:
   302	            if MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale) {
   303	                multitouchOwner = .pinch
   304	                return true
   305	            }
   306	            if multitouchOwner == .pinch {
   307	                return true
   308	            }
   309	            multitouchOwner = .twoFingerPan
   310	            _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
   311	            return true
   312	
   313	        case .ended:
   314	            let suppressedByPinch = (multitouchOwner == .pinch)
   315	                || MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale)
   316	            isTwoFingerViewportPanActive = false
   317	            notifyTwoFingerViewportPanActive(false)
   318	            resetMultitouchOwnershipIfIdle()
   319	            if !suppressedByPinch && hypot(velocity.x, velocity.y) > 45.0 {
   320	                startKineticViewportPan(initialVelocityPointsPerSec: velocity)
   321	            }
   322	            syncInteractiveGestureActiveState()
   323	            return false
   324	
   325	        case .cancelled:
   326	            isTwoFingerViewportPanActive = false
   327	            notifyTwoFingerViewportPanActive(false)
   328	            resetMultitouchOwnershipIfIdle()
   329	            syncInteractiveGestureActiveState()
   330	            return false
   331	        }
   332	    }
   333	
   334	    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
   335	        guard let phase = gesturePhase(from: gesture.state) else { return }
   336	        handlePinchStep(scale: Double(gesture.scale), location: gesture.location(in: self), phase: phase)
   337	    }
   338	
   339	    public func handlePinchStep(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
   340	        dispatchPinch(scale: scale, location: location, phase: phase)
   341	    }
   342	
   343	    func dispatchPinch(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
   344	        let viewPoint = TerminalPoint(x: Double(location.x), y: Double(location.y))
   345	        switch phase {
   346	        case .began:
   347	            stopKineticScroll()
   348	            dismissEditMenu()
   349	            clearPendingRevealAfterInput()
   350	            isPinchGestureActive = true
   351	            isViewportScalePinchActive = shouldUseViewportScalePinch
   352	            hasForwardedPinchToBridge = false
   353	            syncInteractiveGestureActiveState()
   354	            if isViewportScalePinchActive {
   355	                pinchAnchorHit = nil
   356	                pinchFallbackAnchorPoint = viewPoint
   357	            } else if let hit = hitTestPresentedSnapshot(at: location) {
   358	                pinchAnchorHit = hit
   359	                pinchFallbackAnchorPoint = centerPoint(of: hit.cellRect)
   360	            } else {
   361	                pinchAnchorHit = nil
   362	                pinchFallbackAnchorPoint = viewPoint
   363	            }
   364	            if !isViewportScalePinchActive || !viewportTransform.canPan {
   365	                multitouchOwner = .pinch
   366	                hasForwardedPinchToBridge = true
   367	                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
   368	            }
   369	
   370	        case .changed:
   371	            let wasTwoFingerPan = (multitouchOwner == .twoFingerPan) || isTwoFingerViewportPanActive
   372	            if multitouchOwner != .pinch {
   373	                guard MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: scale) else {
   374	                    return
   375	                }
   376	                multitouchOwner = .pinch
   377	            }
   378	            if !hasForwardedPinchToBridge {
   379	                hasForwardedPinchToBridge = true
   380	                let startAnchor = wasTwoFingerPan ? viewPoint : pinchFallbackAnchorPoint
   381	                eventReceiver?.hostView(self, didChangePinchScale: 1.0, anchorPoint: startAnchor, phase: .began)
   382	            }
   383	            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
   384	            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)
   385	
   386	        case .ended, .cancelled:
   387	            if hasForwardedPinchToBridge {
   388	                let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
   389	                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
   390	            }
   391	            hasForwardedPinchToBridge = false
   392	            pinchAnchorHit = nil
   393	            isViewportScalePinchActive = false
   394	            isPinchGestureActive = false
   395	            resetMultitouchOwnershipIfIdle()
   396	            syncInteractiveGestureActiveState()
   397	        }
   398	    }
   399	
   400	    func gesturePhase(from state: UIGestureRecognizer.State) -> MobileTerminalGesturePhase? {
   401	        switch state {
   402	        case .began: return .began
   403	        case .changed: return .changed
   404	        case .ended: return .ended
   405	        case .cancelled, .failed: return .cancelled
   406	        default: return nil
   407	        }
   408	    }
   409	
   410	    private func resolveCurrentPinchAnchorPoint(fallbackLocation: CGPoint) -> TerminalPoint {
   411	        if let anchorHit = pinchAnchorHit,
   412	           let snapshot = presentedSnapshot,
   413	           let liveLine = snapshot.line(forHistoryRow: anchorHit.historyRow) {
   414	            let rect = liveLine.cellRectPoints(
   415	                column: anchorHit.column, columnSpan: anchorHit.columnSpan, layout: snapshot.layout
   416	            )
   417	            return centerPoint(of: rect)
   418	        }
   419	        if pinchAnchorHit != nil { return pinchFallbackAnchorPoint }
   420	        return TerminalPoint(x: Double(fallbackLocation.x), y: Double(fallbackLocation.y))
   421	    }
   422	
   423	    private func centerPoint(of rect: TerminalRect) -> TerminalPoint {
   424	        TerminalPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.5)
   425	    }
   426	}
   427	
   428	final class WeakMobileViewBox: @unchecked Sendable {
   429	    @MainActor weak var view: MobileTerminalView?
   430	    @MainActor init(view: MobileTerminalView) { self.view = view }
   431	}
   432	#endif

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cat -n App/iOS/Testing/MobileTerminalViewportScalingTests.swift | sed -n '280,401p'; cat -n App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift | sed -n '161,241p'; grep -n -A4 'shouldYield' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift; echo .build/test-all/*/summary.txt | tail -c 160; git --no-optional-locks status --short 2>/dev/null; sed -n '116,151p' /tmp/airtty-term-size-bc-final-specs.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 1927ms:
   280	            }
   281	            ctrl.resetViewportZoom()
   282	            let writesBeforeTwoFinger = observer.acceptedWrites.count
   283	            let pinchAnchor = CGPoint(x: 180, y: 120)
   284	
   285	            // Order A: pinch ends BEFORE 2-finger pan ends with fast velocity (-600 pt/s).
   286	            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
   287	            guard ctrl.blocksOuterHorizontalPaging,
   288	                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: 40, velocityX: 200) else {
   289	                throw TestFailure("Two-finger pan must block outer paging even at left edge")
   290	            }
   291	            tv.handleTwoFingerPanStep(translation: CGPoint(x: -90, y: -35), velocity: .zero, pinchScale: 1.03, phase: .changed)
   292	            let panAfterTwoFinger = ctrl.viewportTransform.panOffset
   293	            guard panAfterTwoFinger.x >= 80, panAfterTwoFinger.y >= 25,
   294	                  observer.acceptedWrites.count == writesBeforeTwoFinger else {
   295	                throw TestFailure("Writable TUI 2-finger pan must pan locally with zero mouse writes")
   296	            }
   297	            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
   298	            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .changed)
   299	            let panAfterPinchA = ctrl.viewportTransform.panOffset
   300	            tv.handleTwoFingerPanStep(translation: CGPoint(x: -40, y: -20), velocity: .zero, pinchScale: 0.85, phase: .changed)
   301	            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
   302	                throw TestFailure("Two-finger pan must yield once pinch crosses 0.08")
   303	            }
   304	            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .ended)
   305	            guard ctrl.blocksOuterHorizontalPaging else {
   306	                throw TestFailure("Two-finger pan still active after pinch end must keep blocking outer paging")
   307	            }
   308	            tv.handleTwoFingerPanStep(translation: CGPoint(x: -30, y: 0), velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .changed)
   309	            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
   310	            await ViewportDisplayTickBarrier.wait(frames: 4)
   311	            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
   312	                throw TestFailure("Order A: pan ending after pinch must NOT drift/start inertia on mounted window")
   313	            }
   314	
   315	            // Order B: 2-finger pan ends BEFORE pinch ends (with fast velocity -600 pt/s).
   316	            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
   317	            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
   318	            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .changed)
   319	            let panAfterPinchB = ctrl.viewportTransform.panOffset
   320	            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 0.90, phase: .ended)
   321	            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .ended)
   322	            await ViewportDisplayTickBarrier.wait(frames: 4)
   323	            guard ctrl.viewportTransform.panOffset == panAfterPinchB else {
   324	                throw TestFailure("Order B: pan ending before pinch must NOT drift/start inertia on mounted window")
   325	            }
   326	
   327	            // R4 P1: Simultaneous subthreshold pinch+pan with moving centroid must NOT double-apply
   328	            // translation and must be callback-order independent across subthreshold -> threshold -> cancel.
   329	            var orderResults: [(sub: TerminalViewportTransform, crossed: TerminalViewportTransform, cancelled: TerminalViewportTransform)] = []
   330	            for pinchFirst in [false, true] {
   331	                ctrl.resetViewportZoom()
   332	                _ = tv.adjustViewportPanOffset(deltaX: 100, deltaY: 40)
   333	                let basePan = ctrl.viewportTransform.panOffset
   334	                let c0 = CGPoint(x: 200, y: 120), c1 = CGPoint(x: 180, y: 120), c2 = CGPoint(x: 170, y: 120)
   335	                if pinchFirst {
   336	                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
   337	                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
   338	                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
   339	                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
   340	                } else {
   341	                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
   342	                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
   343	                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
   344	                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
   345	                }
   346	                let subTF = ctrl.viewportTransform
   347	                guard abs(subTF.panOffset.x - (basePan.x + 20)) <= 0.5, !ctrl.isManualViewportScaleActive else {
   348	                    throw TestFailure("Subthreshold gesture double-applied or zoomed (pinchFirst=\(pinchFirst)): \(subTF)")
   349	                }
   350	                if pinchFirst {
   351	                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
   352	                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
   353	                } else {
   354	                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
   355	                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
   356	                }
   357	                let crossedTF = ctrl.viewportTransform
   358	                guard ctrl.isManualViewportScaleActive, crossedTF.scale < subTF.scale - 0.05 else {
   359	                    throw TestFailure("Threshold crossing did not engage pinch (pinchFirst=\(pinchFirst)): \(crossedTF)")
   360	                }
   361	                tv.handlePinchStep(scale: 0.85, location: c2, phase: .cancelled)
   362	                tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
   363	                let cancelledTF = ctrl.viewportTransform
   364	                guard !ctrl.isManualViewportScaleActive, cancelledTF == subTF else {
   365	                    throw TestFailure("Pinch cancel must restore pre-pinch state (pinchFirst=\(pinchFirst)): \(cancelledTF) vs \(subTF)")
   366	                }
   367	                orderResults.append((subTF, crossedTF, cancelledTF))
   368	            }
   369	            guard orderResults[0].sub == orderResults[1].sub,
   370	                  orderResults[0].crossed == orderResults[1].crossed,
   371	                  orderResults[0].cancelled == orderResults[1].cancelled else {
   372	                throw TestFailure("Simultaneous pinch/pan must be callback-order independent: \(orderResults)")
   373	            }
   374	
   375	            // P1 #3 + #4: Writable alt-screen (mouse OFF) from NON-ZERO pan (120, 30): first consumes panY partially
   376	            // with zero arrow writes, then consumes remaining panY + sends arrow-up while preserving panOffset.x == 120!
   377	            let mouseOff = Data("\u{001B}[?1000l\u{001B}[?1002l\u{001B}[?1006l".utf8)
   378	            await tr.inject(.output(.init(bytes: mouseOff, kind: .live, offsets: UInt64(tuiInit.count)..<UInt64(tuiInit.count + mouseOff.count), shellGeneration: 1)))
   379	            try await MobileTerminalSessionControllerTests.waitUntil(description: "mouse reporting disabled on alt-screen") {
   380	                !ctrl.state.modes.mouseReportingEnabled && ctrl.state.modes.alternateScreen
   381	            }
   382	            ctrl.resetViewportZoom()
   383	            _ = tv.adjustViewportPanOffset(deltaX: 120, deltaY: 30)
   384	            let startAltPan = ctrl.viewportTransform.panOffset
   385	            let writesBeforeAltScroll = observer.acceptedWrites.count
   386	            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .began)
   387	            // Step 1: drag down +20pt consumes panOffset.y (30 -> 10), zero residual arrow writes.
   388	            tv.handleCanvasPanStep(translation: CGPoint(x: 0, y: 20), velocity: .zero, location: touchPt, phase: .changed)
   389	            let midAltPan = ctrl.viewportTransform.panOffset
   390	            guard abs(midAltPan.y - (startAltPan.y - 20)) <= 1.0,
   391	                  abs(midAltPan.x - startAltPan.x) <= 0.5,
   392	                  observer.acceptedWrites.count == writesBeforeAltScroll else {
   393	                throw TestFailure("Partial vertical pan must consume panY before emitting arrows: mid=\(midAltPan)")
   394	            }
   395	            // Step 2: drag down +60pt consumes remaining 10pt to panY==0 and forwards residual as arrow-up WITHOUT moving panOffset.x!
   396	            tv.handleCanvasPanStep(translation: CGPoint(x: 0, y: 60), velocity: .zero, location: touchPt, phase: .changed)
   397	            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .ended)
   398	            try await MobileTerminalSessionControllerTests.waitUntil(description: "alt-screen vertical residual sent arrow key") {
   399	                observer.acceptedWrites.count > writesBeforeAltScroll
   400	            }
   401	            let altWritesText = observer.acceptedWrites.dropFirst(writesBeforeAltScroll).compactMap { String(data: $0, encoding: .utf8) }.joined()
   161	        case .began:
   162	            let currentTF = owner.hostView.viewportTransform
   163	            let useViewportScale = !owner.state.isHistoryOnly && (
   164	                currentTF.isScaled
   165	                    || currentTF.canPan
   166	                    || presentation.transform.manualViewportScale != nil
   167	                    || !owner.state.canWrite
   168	                    || owner.isShareCollabLocked
   169	            )
   170	            if useViewportScale {
   171	                pinchSession = .viewportScale(
   172	                    startManualScale: presentation.transform.manualViewportScale,
   173	                    startEffectiveScale: currentTF.scale,
   174	                    startPanOffset: currentTF.panOffset,
   175	                    startGridAnchor: currentTF.viewToGrid(anchorPoint)
   176	                )
   177	            } else {
   178	                pinchSession = .fontSize(
   179	                    startEffectiveFontSize: owner.effectiveFontSize,
   180	                    startTemporaryOffset: owner.temporaryFontSizeOffset
   181	                )
   182	            }
   183	
   184	        case .changed:
   185	            guard scale.isFinite, scale > 0 else { return }
   186	            switch pinchSession {
   187	            case .viewportScale(_, let startEffectiveScale, _, let startGridAnchor):
   188	                let result = MobileTerminalViewportGeometry.anchoredPinch(
   189	                    startEffectiveScale: startEffectiveScale,
   190	                    startGridAnchor: startGridAnchor,
   191	                    anchorPoint: anchorPoint,
   192	                    pinchScale: scale,
   193	                    fontPointSize: Double(owner.effectiveFontSize),
   194	                    gridCols: owner.remoteGridSize.cols,
   195	                    gridRows: owner.remoteGridSize.rows,
   196	                    cellWidthPoints: currentLayoutSnapshot.cellMetrics.widthPoints,
   197	                    cellHeightPoints: currentLayoutSnapshot.cellMetrics.heightPoints,
   198	                    viewportBoundsPoints: currentLayoutSnapshot.viewportBoundsPoints,
   199	                    contentInsets: presentation.transform.contentInsets,
   200	                    minViewportScale: presentation.transform.minViewportScale
   201	                )
   202	                applyViewportTransformUpdate(
   203	                    manualViewportScale: result.manualScale,
   204	                    panOffset: result.transform.panOffset,
   205	                    owner: owner
   206	                )
   207	            case .fontSize(let startEffectiveFontSize, _):
   208	                owner.applyPinchTargetFontSize(
   209	                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startEffectiveFontSize * CGFloat(scale))
   210	                )
   211	            case nil:
   212	                let startFont = owner.effectiveFontSize
   213	                pinchSession = .fontSize(
   214	                    startEffectiveFontSize: startFont,
   215	                    startTemporaryOffset: owner.temporaryFontSizeOffset
   216	                )
   217	                owner.applyPinchTargetFontSize(
   218	                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startFont * CGFloat(scale))
   219	                )
   220	            }
   221	
   222	        case .ended:
   223	            let endedSession = pinchSession
   224	            pinchSession = nil
   225	            if case .fontSize = endedSession {
   226	                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
   227	            }
   228	
   229	        case .cancelled:
   230	            let cancelledSession = pinchSession
   231	            pinchSession = nil
   232	            switch cancelledSession {
   233	            case .viewportScale(let startManualScale, _, let startPanOffset, _):
   234	                applyViewportTransformUpdate(
   235	                    manualViewportScale: startManualScale,
   236	                    panOffset: startPanOffset,
   237	                    owner: owner
   238	                )
   239	            case .fontSize(_, let startTemporaryOffset):
   240	                owner.restoreTemporaryFontSizeOffset(startTemporaryOffset)
   241	                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
134:    public static func shouldYieldTwoFingerPanToPinch(pinchScale: Double) -> Bool {
135-        pinchScale.isFinite && abs(pinchScale - 1.0) > pinchYieldScaleDelta
136-    }
137-
138-    /// Reports whether outer `TabView(.page)` horizontal paging may claim a horizontal drag:
004050-69927/summary.txt .build/test-all/20261226-004545-78364/summary.txt .build/test-all/20261226-005528-88642/summary.txt .build/test-all/latest/summary.txt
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
?? docs/refactor/dispatch/TERM-size-C-review5-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review5-codex.md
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


hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "cat .build/test-all/20261226-005528-88642/summary.txt; grep -nE '1.08|0.92|YieldTwo|pinchYield' Packages/SwiftTerm/{Tests/SwiftTermTests/MobileTerminalViewportGeometryTests,Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry}.swift; grep -nE '#44|forbidden' docs/refactor/dispatch/TERM-size-C-review[1-4]-codex.md | cut -c1-240 | head; sed -n '250,263p' .agents/skills/apple-design/SKILL.md; cat docs/refactor/cards/AGY-CODE-RULES.md | head -30; git diff --check 2>/dev/null; echo status="'$?; git ls-files -mo --exclude-standard -- '"'App/*.swift' 'Packages/*.swift' 2>/dev/null | xargs wc -l; git diff -U0 2>/dev/null | grep '"'^+'"' | grep -E 'Task\\.(yield|sleep)|try\\?|catch *\\{ *\\}|catch *\\{ *"'$'"'; git ls-files -o --exclude-standard -- 'App/*.swift' 'Packages/*.swift' 2>/dev/null | xargs grep -nE 'Task\\.(yield|sleep)|try\\?|catch *\\{ *\\}|catch *\\{ *"'$'"'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-faQQq9/checkout'...
fatal: early EOF
 succeeded in 8030ms:
# AirTTY test-all summary
运行目录: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710/.build/test-all/20261226-005528-88642
命令: ./scripts/test-all.sh --only standards,swift,ios
开始: 2026-12-26 00:55:28    结束: 2026-12-26 00:58:25    总耗时: 2m57s
选择: 分步 --only standards,swift,ios
轨道: direct — Official Website Direct Developer ID (Default, SSHMON_MAS_BUILD=NO)
构建配置: macOS: Debug, SSHMON_MAS_BUILD=NO, CODE_SIGNING_ALLOWED=NO, ONLY_ACTIVE_ARCH=YES, destination platform=macOS; iOS: Debug, generic/platform=iOS Simulator; Go: GOFLAGS=-mod=readonly, race packages ./ptyhost/... ./connsvc/... ./netd/... ./conn/... ./sshcore/...
工具链: go version go1.25.14 darwin/arm64; Xcode 27.2 Build version 27B52 ; swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)

结论: PARTIAL
标记: PARTIAL
退出码: 0

## 源码状态（范围: 仓库全部路径，排除 docs/ 与 *.md；另记被忽略的构建输入）
[开始] HEAD ddd0b664cac0a8e2bc9861ac89af32b219f56648
[开始] git status --short（源码范围）30 项，sha256 f23135c70dd5c7ed7f84a1d32373e81125fccfc4216bcee89269fd49b1b22f18
[开始]    M App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
[开始]    M App/iOS/MobileTerminalSessionController.swift
[开始]    M App/iOS/Terminal/MobileFullScreenTerminalView.swift
[开始]    M App/iOS/Terminal/MobileTerminalSessionContracts.swift
[开始]    M App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift
[开始]    M App/iOS/Terminal/TerminalSessionPage.swift
[开始]    M App/iOS/Terminal/TerminalSessionStateControls.swift
[开始]    M App/iOS/Terminal/TerminalSessionStatePresentation.swift
[开始]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift
[开始]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift
[开始]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
[开始]    M App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
[开始]    M App/iOS/Testing/MobileTerminalSessionControllerTests.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+Accessibility.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ScrollPhysics.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift
[开始]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
[开始]    M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
[开始]    M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
[开始]   ?? App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift
[开始]   ?? App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift
[开始]   ?? App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
[开始]   ?? App/iOS/Testing/MobileTerminalViewportScalingTests.swift
[开始]   ?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
[开始]   ?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift
[开始]   ?? Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift
[开始] 暂存差异 sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
[开始] 未暂存差异 sha256 152b2d42357fcd1947bacdaab0d8cb83890a78fdaaada19f9f08d5d88876053d
[开始] 未跟踪源码 7 个，内容 sha256 d57d1aa478d9b66039df4c2e26c44d62f35cd0489ca53f9238336eabfbb93843
[开始] 被忽略的构建输入 Config/Local.xcconfig:absent
[结束] HEAD ddd0b664cac0a8e2bc9861ac89af32b219f56648
[结束] git status --short（源码范围）30 项，sha256 f23135c70dd5c7ed7f84a1d32373e81125fccfc4216bcee89269fd49b1b22f18
[结束]    M App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
[结束]    M App/iOS/MobileTerminalSessionController.swift
[结束]    M App/iOS/Terminal/MobileFullScreenTerminalView.swift
[结束]    M App/iOS/Terminal/MobileTerminalSessionContracts.swift
[结束]    M App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift
[结束]    M App/iOS/Terminal/TerminalSessionPage.swift
[结束]    M App/iOS/Terminal/TerminalSessionStateControls.swift
[结束]    M App/iOS/Terminal/TerminalSessionStatePresentation.swift
[结束]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift
[结束]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift
[结束]    M App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
[结束]    M App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
[结束]    M App/iOS/Testing/MobileTerminalSessionControllerTests.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+Accessibility.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ScrollPhysics.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift
[结束]    M Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
[结束]    M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
[结束]    M Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
[结束]   ?? App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift
[结束]   ?? App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift
[结束]   ?? App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
[结束]   ?? App/iOS/Testing/MobileTerminalViewportScalingTests.swift
[结束]   ?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
[结束]   ?? Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift
[结束]   ?? Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift
[结束] 暂存差异 sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
[结束] 未暂存差异 sha256 152b2d42357fcd1947bacdaab0d8cb83890a78fdaaada19f9f08d5d88876053d
[结束] 未跟踪源码 7 个，内容 sha256 d57d1aa478d9b66039df4c2e26c44d62f35cd0489ca53f9238336eabfbb93843
[结束] 被忽略的构建输入 Config/Local.xcconfig:absent
源码一致性: 一致

## netd 夹具
来源: 本次运行从当前源码构建
构建目录: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710/.build/test-all/20261226-005528-88642/netd-fixture
传给测试的目录 (TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR): (App 测试未运行)
App 测试未运行，夹具未传给任何测试。
SSHMonKit ConnectionNetdIntegrationTests 在测试内从当前源码自行构建 netd，不读夹具目录。

## 步骤
步骤                结果           退出码    开始                   耗时       说明
apple-standards   PASS         0      2026-12-26 00:55:28  0m07s    Apple 标准检查
data-isolation    PASS         0      2026-12-26 00:55:35  0m01s    
unwired-hooks     PASS         0      2026-12-26 00:55:36  0m01s    未接线钩子检查
go-file-size      PASS         0      2026-12-26 00:55:37  0m00s    Go 文件行数检查
go-vet            DESELECTED   -      -                    -        go vet ./...
go-test           DESELECTED   -      -                    -        go test -count=1 -json ./...
go-race           DESELECTED   -      -                    -        go test -race（ptyhost connsvc netd conn sshcore）
swift-sshmonkit   PASS         0      2026-12-26 00:55:37  1m33s    swift test SSHMonKit
swift-swiftterm   PASS         0      2026-12-26 00:57:10  0m24s    swift test SwiftTerm
netd-fixture      DESELECTED   -      -                    -        从当前源码构建 netd 夹具
macos-app         DESELECTED   -      -                    -        macOS App 测试（xcodebuild test）
ios-build         PASS         0      2026-12-26 00:57:34  0m20s    iOS 与 Widget 构建
ios-tests         PASS         0      2026-12-26 00:57:54  0m30s    iOS / iPadOS 模拟器验证套件（iPhone + iPad）
required-tests    PASS         0      2026-12-26 00:58:24  0m00s    必跑真实进程用例
日志: <运行目录>/logs/<步骤>.log；原始结果: go-test.json、go-race.json、macos-app.xcresult

## 测试计数（解析自测试输出）
ios-tests: 通过 179，失败 0，跳过 0
swift-sshmonkit: 通过 1256，失败 0，跳过 2
swift-swiftterm: 通过 312，失败 0，跳过 7

## 必跑真实进程用例（direct 轨道）
NOT-EVALUATED go-test         sshmon/mesh/connsvc/TestP209R34ProxyJumpCertificate — 步骤未执行
NOT-EVALUATED go-test         sshmon/mesh/connsvc/TestP209R34MasterBusiness — 步骤未执行
NOT-EVALUATED go-test         sshmon/mesh/connsvc/TestP209R34CancelDial — 步骤未执行
PASS          swift-sshmonkit SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd
NOT-EVALUATED macos-app       SSHMonAppTests.AirTTYNetdKillTests/testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested — 步骤未执行
NOT-EVALUATED macos-app       SSHMonAppTests.AirTTYNetdKillTests/testRealNetdSFTPRoundTripAndMonitorFrameWhenRequested — 步骤未执行
NOT-EVALUATED macos-app       SSHMonAppTests.AirTTYNetdKillTests/testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce — 步骤未执行
NOT-EVALUATED macos-app       SSHMonAppTests.AirTTYNetdKillTests/testRealNetdControlPlaneWhenRequested — 步骤未执行
NOT-EVALUATED macos-app       SSHMonAppTests.AirTTYDaemonStatusTests/testRealUnixSocketRefreshesSettingsFromDaemonStatusEvent — 步骤未执行
N/A           macos-app       SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealInProcessRuntimeSharesMeshAndLocalPTY — mas 轨道用例，本轨道编译排除，不计为通过
N/A           macos-app       SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealCBridgeRefreshesSettingsFromDaemonStatusEvent — mas 轨道用例，本轨道编译排除，不计为通过

## 跳过项
### 无测试包（0）
### 环境跳过（1）
- [swift-sshmonkit] SSHMonSSHMacTests.SSHAuthenticationTests/testRealBuiltHelperHasReadableSignatureAndCannotImpersonateParent — Build SSHMonAskpass first
### 默认关闭的基准（8）
- [swift-sshmonkit] SSHMonCoreTests.TerminalSessionThroughputTests/testBenchmarkFiftyMiBThroughputAndMainThreadHeartbeat — Opt-in benchmark (set AIRTTY_P202B1B_BENCH=1)
- [swift-swiftterm] SwiftTermTests.TerminalCheckpointTests/testBenchmark — (no reason given)
- [swift-swiftterm] SwiftTermTests.TerminalFeedBenchmarkTests/testFiftyMiBWith120HzDisplay — Opt-in release benchmark
- [swift-swiftterm] SwiftTermTests.TerminalRenderIntegrationLockBenchmarks/testLockAndFrameCorporaAllSeven — Opt-in release benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)
- [swift-swiftterm] SwiftTermTests.TerminalRenderIntegrationUXContinuityBenchmarks/testUXContinuity100kLinesAnd50MiBConcurrentScroll — Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)
- [swift-swiftterm] SwiftTermTests.TerminalRenderIntegrationUXContinuityBenchmarks/testUXFontThemeSwitch100kResizeReflowAndVisibleIdle — Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)
- [swift-swiftterm] SwiftTermTests.TerminalRenderIntegrationUXLatencyBenchmarks/testUXColdAndWarmFirstFrameAndResumeLatency — Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)
- [swift-swiftterm] SwiftTermTests.TerminalRenderIntegrationUXLatencyBenchmarks/testUXInteractionLatencyFourConditions — Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)
### 其他跳过（测试内无条件跳过，需人工确认）（0）
### 未选择的步骤（5）
- go-vet
- go-test
- go-race
- netd-fixture
- macos-app

## 失败用例（0）
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:126:        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.07))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:127:        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.93))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:128:        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.09))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:129:        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.91))
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:15:    public static let pinchYieldScaleDelta: Double = 0.08
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:134:    public static func shouldYieldTwoFingerPanToPinch(pinchScale: Double) -> Bool {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:135:        pinchScale.isFinite && abs(pinchScale - 1.0) > pinchYieldScaleDelta
docs/refactor/dispatch/TERM-size-C-review3-codex.md:16:## Coordinator Scope Approvals (#44)
docs/refactor/dispatch/TERM-size-C-review3-codex.md:17:The coordinator explicitly approved (`#44`):
docs/refactor/dispatch/TERM-size-C-review4-codex.md:24:2. Authoritative spec: `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, `.agents/skills/apple-design/SKILL.md`, and Coordinator #44 ap
docs/refactor/dispatch/TERM-size-C-review4-codex.md:41:   - Confirm zero new regressions, zero edits to forbidden directories (`mesh/`, `Packages/SSHMonKit/`, `App/macOS/`, `Packages/SwiftTerm/Sources/SwiftTerm/Mac/`), only `TerminalRenderS
docs/refactor/dispatch/TERM-size-C-review4-codex.md:126:Reviewed HEAD `ddd0b664`, the working-tree diff, all seven new Swift files, Round 2 findings, §三, repository rules and Apple Design guidance. Coordinator approval #44 is accepted. No f
docs/refactor/dispatch/TERM-size-C-review4-codex.md:190:| P2 #6 — Whitelist | **Closed** | Coordinator approval #44 covers the expanded scope. |
#### Lens 4: Interaction (findings are usually Medium)

Distilled from `feedback.md`, `loading.md`, `modality.md`, `alerts.md`, `undo-and-redo.md`, and
`entering-data.md`:

- Something appears immediately while loading, people can keep working, and progress is
  determinate when possible.
- Feedback lives in the interface, not in alerts. Alerts are rare, direct, never shown on launch,
  never used for common undoable actions, and never default to OK unless purely informational.
- Destructive, irreversible actions get a warning and a Cancel. Undo covers the rest.
- Modal views have an obvious way out and a single short task.
- Data entry pulls from the system, offers choices over typing, validates dynamically, and never
  prepopulates a password.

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

status=0
     280 App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift
     102 App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift
     465 App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
     497 App/iOS/Testing/MobileTerminalViewportScalingTests.swift
     432 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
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
     487 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
     457 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
     483 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
   11804 total
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:33:            } catch {
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:327:        let revealedCaret = try XCTUnwrap(revealed.presentedSnapshot.preeditGeometry?.insertionCaretRect)

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "sed -n '16,23p' docs/refactor/dispatch/TERM-size-C-review3-codex.md; sed -n '33,36p' App/iOS/Testing/MobileTerminalViewportScalingTests.swift; cat -n Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift | sed -n '99,124p'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
## Coordinator Scope Approvals (#44)
The coordinator explicitly approved (`#44`):
1. The 4-line parity fix in `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift:245-266` (`handleNonScreenCompletion` captures `(newlyPublished, box.onPresentedSnapshot)` inside `storage.withLock` and invokes `observer?(published)` strictly outside the lock on `event.kind == .simulator`, matching `handleGPUPresented`).
2. Expanded C whitelist covering the 4 existing iOS test files (`MobileIOSFeatureVerificationSuite.swift`, `+SessionContractTests.swift`, `+RecoveryUIAndParityTests.swift`, `MobileTerminalSessionControllerTests.swift`) and the 5 sibling `<= 500L` split files (`MobileTerminalViewportGeometry.swift`, `MobileTerminalView+ViewportTransform.swift`, `MobileTerminalSessionCoreBridge+Viewport.swift`, `TerminalSessionStateControls+FeedbackBars.swift`, `MobileTerminalViewportScalingTests+UI.swift`).

## Round 2 Redesign — Verify Every P1 & P2 Closure Structurally

1. **R2 P1 #1 & #2 (Single-owner cursor reveal — zero piggybacking on `Core.inputFollowRequested`)**:
            } catch {
                assertionFailure("Unconditional frame wait cannot throw: \(error)")
            }
        }
    99	        anchorPoint: TerminalPoint,
   100	        pinchScale: Double,
   101	        fontPointSize: Double,
   102	        gridCols: Int,
   103	        gridRows: Int,
   104	        cellWidthPoints: Double,
   105	        cellHeightPoints: Double,
   106	        viewportBoundsPoints: TerminalRect,
   107	        contentInsets: TerminalEdgeInsets,
   108	        minViewportScale: Double
   109	    ) -> AnchoredPinchResult {
   110	        let safeStart = min(1.0, max(1e-4, startEffectiveScale.isFinite ? startEffectiveScale : 1.0))
   111	        let safePinch = (pinchScale.isFinite && pinchScale > 0) ? pinchScale : 1.0
   112	        let floorScale = minManualViewportScale(forFontPointSize: fontPointSize)
   113	        let targetScale = min(1.0, max(floorScale, safeStart * safePinch))
   114	
   115	        let ax = contentInsets.leading
   116	        let ay = contentInsets.top
   117	        let desiredPanX = ax + (startGridAnchor.x - ax) * targetScale - anchorPoint.x
   118	        let desiredPanY = ay + (startGridAnchor.y - ay) * targetScale - anchorPoint.y
   119	
   120	        let transform = TerminalViewportTransform.compute(
   121	            gridCols: gridCols,
   122	            gridRows: gridRows,
   123	            cellWidthPoints: cellWidthPoints,
   124	            cellHeightPoints: cellHeightPoints,

hook: PostToolUse
hook: PostToolUse Completed
codex
**Verdict: REQUEST_CHANGES**  
**P0: 0 | P1: 1 | P2: 1**

Round 4’s double-application defect is closed. However, the ownership handoff drops centroid translation on the threshold-crossing frame.

## Round 4 closure verification

| Requirement | Result |
|---|---|
| Single translation owner below threshold | PASS |
| No premature bridge forwarding | PASS |
| Immediate non-pannable and font-size pinch ownership | PASS |
| Pinch ownership latch and inertia suppression | PASS |
| Cancellation restores pre-pinch state | PASS |
| Both tested callback orders produce identical transforms | PASS |
| Centroid anchoring across threshold crossing | **FAIL** |
| Exact `0.08` boundary | **FAIL** |

## P1 — Threshold handoff loses centroid translation

**Locations**

- `MobileTerminalView+ViewportTransform.swift:301–310,370–384`
- `MobileTerminalSessionCoreBridge+Viewport.swift:171–175,187–205`
- `MobileTerminalViewportGeometry.swift:115–118`
- `MobileTerminalViewportScalingTests.swift:350–360`

The pan handler discards the crossing frame’s translation. The pinch handler then uses the **current centroid** for both its synthetic `.began` and `.changed`, losing the movement since the previous frame.

**Concrete counterexample**

Assume an oversized grid, zero insets, sufficient pan range and no scale clamping.

| Step | Centroid | Pan X |
|---|---:|---:|
| Initial | 200 | 100 |
| Subthreshold `1.03` | 180 | 120 |
| Crossing `0.85`, expected | 170 | 85 |
| Crossing `0.85`, actual | 170 | 76.5 |

Expected anchored pan is `(120 + 180) × 0.85 − 170 = 85`.

The implementation computes `(120 + 170) × 0.85 − 170 = 76.5`.

The content slips **8.5 pt** relative to the fingers. Both callback orders produce the same incorrect result.

The regression test checks that scale decreases and both orders agree, but never asserts the expected crossing-frame anchor position.

**Required correction:** Preserve the grid point under the last consumed centroid through ownership transfer. Assert its projected position at the crossing centroid in both callback orders while retaining exact cancellation rollback.

## P2 — Exact upper threshold incorrectly yields

**Location:** `MobileTerminalViewportGeometry.swift:134–135`

For `Double(1.08)`, subtraction produces approximately `0.08000000000000007`, which exceeds `0.08`. Consequently, the nominal upper boundary incorrectly claims pinch ownership.

`MobileTerminalViewportGeometryTests.swift:126–129` covers values on either side but omits both exact boundaries.

Compare against the closed interval endpoints directly and add deterministic `1.08` and `0.92` assertions.

## Hygiene

| Check | Result |
|---|---|
| HEAD | `ddd0b664` |
| Forbidden directories | PASS |
| Coordinator #44 scope | PASS |
| Apple rendering changes | PASS — mailbox only |
| Swift file sizes | PASS — 30 files, maximum 497 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| New `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Unwired hooks | Recorded PASS |
| Latest recorded test run | **PARTIAL** — all selected checks passed |

`.build/test-all/20261226-005528-88642/summary.txt` reports 179 iOS, 312 SwiftTerm and 1,256 SSHMonKit tests passed, with zero failures. Full dual-track acceptance remains unverified.

No files were modified or tests rerun during this read-only review.
hook: Stop
hook: Stop Completed
tokens used
41,661
**Verdict: REQUEST_CHANGES**  
**P0: 0 | P1: 1 | P2: 1**

Round 4’s double-application defect is closed. However, the ownership handoff drops centroid translation on the threshold-crossing frame.

## Round 4 closure verification

| Requirement | Result |
|---|---|
| Single translation owner below threshold | PASS |
| No premature bridge forwarding | PASS |
| Immediate non-pannable and font-size pinch ownership | PASS |
| Pinch ownership latch and inertia suppression | PASS |
| Cancellation restores pre-pinch state | PASS |
| Both tested callback orders produce identical transforms | PASS |
| Centroid anchoring across threshold crossing | **FAIL** |
| Exact `0.08` boundary | **FAIL** |

## P1 — Threshold handoff loses centroid translation

**Locations**

- `MobileTerminalView+ViewportTransform.swift:301–310,370–384`
- `MobileTerminalSessionCoreBridge+Viewport.swift:171–175,187–205`
- `MobileTerminalViewportGeometry.swift:115–118`
- `MobileTerminalViewportScalingTests.swift:350–360`

The pan handler discards the crossing frame’s translation. The pinch handler then uses the **current centroid** for both its synthetic `.began` and `.changed`, losing the movement since the previous frame.

**Concrete counterexample**

Assume an oversized grid, zero insets, sufficient pan range and no scale clamping.

| Step | Centroid | Pan X |
|---|---:|---:|
| Initial | 200 | 100 |
| Subthreshold `1.03` | 180 | 120 |
| Crossing `0.85`, expected | 170 | 85 |
| Crossing `0.85`, actual | 170 | 76.5 |

Expected anchored pan is `(120 + 180) × 0.85 − 170 = 85`.

The implementation computes `(120 + 170) × 0.85 − 170 = 76.5`.

The content slips **8.5 pt** relative to the fingers. Both callback orders produce the same incorrect result.

The regression test checks that scale decreases and both orders agree, but never asserts the expected crossing-frame anchor position.

**Required correction:** Preserve the grid point under the last consumed centroid through ownership transfer. Assert its projected position at the crossing centroid in both callback orders while retaining exact cancellation rollback.

## P2 — Exact upper threshold incorrectly yields

**Location:** `MobileTerminalViewportGeometry.swift:134–135`

For `Double(1.08)`, subtraction produces approximately `0.08000000000000007`, which exceeds `0.08`. Consequently, the nominal upper boundary incorrectly claims pinch ownership.

`MobileTerminalViewportGeometryTests.swift:126–129` covers values on either side but omits both exact boundaries.

Compare against the closed interval endpoints directly and add deterministic `1.08` and `0.92` assertions.

## Hygiene

| Check | Result |
|---|---|
| HEAD | `ddd0b664` |
| Forbidden directories | PASS |
| Coordinator #44 scope | PASS |
| Apple rendering changes | PASS — mailbox only |
| Swift file sizes | PASS — 30 files, maximum 497 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| New `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Unwired hooks | Recorded PASS |
| Latest recorded test run | **PARTIAL** — all selected checks passed |

`.build/test-all/20261226-005528-88642/summary.txt` reports 179 iOS, 312 SwiftTerm and 1,256 SSHMonKit tests passed, with zero failures. Full dual-track acceptance remains unverified.

No files were modified or tests rerun during this read-only review.
