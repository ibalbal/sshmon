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
session id: 01a2ae2a-667c-76d2-930b-48411308d31b
--------
user
You are performing a strict, read-only adversarial code review (Round 6 — final closure verification) of **TERM-size-C** in the current working tree (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710`, HEAD `ddd0b664`, uncommitted TERM-size-C changes).

Do NOT modify any files. Only read files and run read-only git/grep/wc commands.

### Authoritative context
1. Read `docs/refactor/dispatch/TERM-size-C-review5-codex.last.md` (Round 5 verdict: `REQUEST_CHANGES`, `P0: 0 | P1: 1 | P2: 1`; all Round 1–4 items closed except threshold-crossing centroid handoff slip and exact `1.08` IEEE-754 boundary).
2. Authoritative spec: `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, `.agents/skills/apple-design/SKILL.md`, and Coordinator #44 scope approval.

### Round 5 fixes to verify rigorously
1. **R5 P1 (Threshold handoff preserves last consumed centroid)**:
   - Inspect `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift` (`dispatchPinch`):
     - During subthreshold `|scale - 1| <= 0.08`, updates `pinchFallbackAnchorPoint = viewPoint` (for viewport-scale pinch) before returning.
     - On threshold crossing, forwards synthetic `.began(scale: 1.0, anchorPoint: pinchFallbackAnchorPoint)` followed by `.changed(scale: scale, anchorPoint: anchor)`.
     - Verify the exact R5 counterexample (`initial pan 100, c0=200 -> subthreshold 1.03, c1=180, pan 120 -> crossing 0.85, c2=170`): computes `(120 + 180) * 0.85 - 170 = 85.0`, projecting `gridUnderC1` to `170.0` (0.0 pt slip!) across BOTH callback orders, and `.cancelled` restores exact pre-pinch `subTF` (`pan 120`, `manualViewportScale = nil`).
   - Inspect `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`: verifies `mappedC1 == c2` (`<= 0.5pt`) AND exact callback-order equality across `subTF`, `crossedTF`, and `cancelledTF`.
2. **R5 P2 (Exact closed-interval `0.92` / `1.08` threshold boundary)**:
   - Inspect `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift` (`shouldYieldTwoFingerPanToPinch`): compares directly against `lowerBound = 1.0 - pinchYieldScaleDelta` and `upperBound = 1.0 + pinchYieldScaleDelta` so `1.08` and `0.92` both return `false`, while `1.0801` and `0.9199` return `true`.
   - Inspect `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`: asserts `1.08 == false`, `0.92 == false`, `1.0801 == true`, `0.9199 == true`.
3. **Final hygiene check**:
   - Confirm forbidden directories unchanged, Apple scope limited to approved `TerminalRenderSurfaceMailbox.swift`, all 30 modified/new Swift files `<= 500` lines, zero new `Task.yield()` / `Task.sleep` / `try?` / empty `catch`, `git diff --check` clean, and latest `.build/test-all/<ts>/summary.txt` green.

### Output format
- Start with `**Verdict: APPROVE**` or `**Verdict: REQUEST_CHANGES**` and `**P0: X | P1: Y | P2: Z**`.
- Include Round 5 closure table and concise hygiene verification.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll read the review history and governing specs, then trace both callback orders and check the working tree. I’ll use the Apple design skill for the requested scope review and keep every check read-only.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "git rev-parse --short HEAD; git ls-files --others --directory --ignored --exclude-standard .codegraph; wc -l docs/refactor/{PLAN,TASKS}.md; grep '"'^#'"' docs/refactor/PLAN.md | tail -25; head -12 docs/refactor/TASKS.md; cat docs/refactor/dispatch/TERM-size-C-review5-codex.last.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 4517ms:
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-MspsuX2S' (errno=Operation not permitted)
2026-12-26 01:05:54.936 xcodebuild[7392:119731562]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 01:05:55.147 xcodebuild[7392:119731560] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-7GPxrMjc' (errno=Operation not permitted)
2026-12-26 01:05:55.730 xcodebuild[7394:119731636]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 01:05:55.853 xcodebuild[7394:119731626] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
ddd0b664
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-OcoB68Dp' (errno=Operation not permitted)
2026-12-26 01:05:57.134 xcodebuild[7413:119731825]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 01:05:57.261 xcodebuild[7413:119731812] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-rG9njSpm' (errno=Operation not permitted)
2026-12-26 01:05:57.817 xcodebuild[7421:119731886]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-26 01:05:57.946 xcodebuild[7421:119731884] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
     441 docs/refactor/PLAN.md
     257 docs/refactor/TASKS.md
     698 total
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
hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "echo .codegraph*(N) .build/test-all/*/summary.txt(N[-1]); grep -A28 '"'^## 三'"' /tmp/airtty-term-size-bc-final-specs.md; grep -E '"'^#|500|catch'"' docs/refactor/cards/AGY-CODE-RULES.md; head -35 .agents/skills/apple-design/SKILL.md; grep -n '44' docs/refactor/dispatch/TERM-size-C*md | cut -c1-180 | head; git --no-optional-locks status --short -uall 2>/dev/null" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 1954ms:
.build/test-all/latest/summary.txt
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
# agy 代码要求（每次派发必读）
## 0. 欢迎更好的做法
## 1. 先找所有者，再写代码
## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
- **吞错**：`try?`、空 `catch`、把错误转成「空结果」。
## 3. 必须做到
- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
## 4. 报告必须包含
## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
## 不得擅自上传或下载大文件（用户 2026-12-22）
## 数据隔离（2026-12-24 起，硬性）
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

Rules for using them:

- **Read before you cite.** Open the file and quote the guideline. Do not review from memory;
docs/refactor/dispatch/TERM-size-C-review1-codex.last.md:125:At 0.5× scaling, a 16 pt row becomes 8 pt high. The geometry correctly provides a 44 pt touch frame.
docs/refactor/dispatch/TERM-size-C-review1-codex.last.md:127:However, `MobileSelectionHandleView.draw(_:)` derives its stem length from that 44 pt frame:
docs/refactor/dispatch/TERM-size-C-review1-codex.last.md:139:Separate visual geometry from touch geometry. Have the geometry owner return scaled stem and knob coordinates alongside
docs/refactor/dispatch/TERM-size-C-review1-codex.last.md:175:- `MobileTerminalSessionCoreBridge+Viewport.swift:9–114,144–164,266–286`
docs/refactor/dispatch/TERM-size-C-review1-codex.md:42:   - Teardrop handles derive height/alignment from scaled `startRect.height`/`endRect.height` with `>= 44×44 pt` hit targets.
docs/refactor/dispatch/TERM-size-C-review1-codex.md:50:   - Manual zoom active: wired `"适应屏幕"` (`resetViewportZoom()`), `>= 44×44 pt`, Dynamic Type, High Contrast, Reduce Motion, i
docs/refactor/dispatch/TERM-size-C-review2-codex.last.md:114:| #6 Selection handles | **Closed** | Scaled visual stem and knob geometry are separated from the minimum 44×44 pt touc
docs/refactor/dispatch/TERM-size-C-review2-codex.md:36:5. **R1 P1 #6 (Scaled teardrop selection handle visual stem vs `>= 44×44 pt` touch target)**:
docs/refactor/dispatch/TERM-size-C-review2-codex.md:37:   - Verify `MobileTerminalViewportGeometry.SelectionHandleLayout` cleanly separates `touchFrame` (`>= 44×44 pt`) from `stemR
docs/refactor/dispatch/TERM-size-C-review2-codex.md:40:   - Verify `TerminalSessionHeaderBar` in `TerminalSessionStateControls.swift` ends `ViewThatFits` with `compactWrappedLayout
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
?? .agents/skills/emil-animation-vocabulary/SKILL.md
?? .agents/skills/emil-apple-design/SKILL.md
?? .agents/skills/emil-break-ui/CATALOG.md
?? .agents/skills/emil-break-ui/SKILL.md
?? .agents/skills/emil-choreograph/RECIPES.md
?? .agents/skills/emil-choreograph/SKILL.md
?? .agents/skills/emil-gestures/SKILL.md
?? .agents/skills/emil-interrupt-ui/SKILL.md
?? .agents/skills/emil-remove-animations/SKILL.md
?? .agents/skills/emil-review-animations/SKILL.md
?? .agents/skills/emil-review-animations/STANDARDS.md
?? .agents/skills/emil-write-swift/SKILL.md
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
?? docs/refactor/dispatch/TERM-size-C-review6-codex.last.md
?? docs/refactor/dispatch/TERM-size-C-review6-codex.md

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "sed -n '260,414p' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift; sed -n '300,390p' App/iOS/Testing/MobileTerminalViewportScalingTests.swift; sed -n '155,223p' App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift; grep -nE 'Bound|pinchYield|1\\.08|0\\.92|9199' Packages/SwiftTerm/{Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry,Tests/SwiftTermTests/MobileTerminalViewportGeometryTests}.swift; echo .build/test-all/2*/summary.txt(N[-1]); tail -18 .build/test-all/latest/summary.txt; grep -A13 '"'^### C.2'"' /tmp/airtty-term-size-bc-final-specs.md; grep -h '#44' docs/refactor/dispatch/TERM-size-C*md | head -5" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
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
            if multitouchOwner == .none {
                multitouchOwner = .twoFingerPan
            }
            notifyTwoFingerViewportPanActive(true)
            syncInteractiveGestureActiveState()
            return false

        case .changed:
            if MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale) {
                multitouchOwner = .pinch
                return true
            }
            if multitouchOwner == .pinch {
                return true
            }
            multitouchOwner = .twoFingerPan
            _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
            return true

        case .ended:
            let suppressedByPinch = (multitouchOwner == .pinch)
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
            hasForwardedPinchToBridge = false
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
            if !isViewportScalePinchActive || !viewportTransform.canPan {
                multitouchOwner = .pinch
                hasForwardedPinchToBridge = true
                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
            }

        case .changed:
            if multitouchOwner != .pinch {
                guard MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: scale) else {
                    if isViewportScalePinchActive {
                        pinchFallbackAnchorPoint = viewPoint
                    }
                    return
                }
                multitouchOwner = .pinch
            }
            if !hasForwardedPinchToBridge {
                hasForwardedPinchToBridge = true
                eventReceiver?.hostView(self, didChangePinchScale: 1.0, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
            }
            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)

        case .ended, .cancelled:
            if hasForwardedPinchToBridge {
                let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
            }
            hasForwardedPinchToBridge = false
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
            tv.handleTwoFingerPanStep(translation: CGPoint(x: -40, y: -20), velocity: .zero, pinchScale: 0.85, phase: .changed)
            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
                throw TestFailure("Two-finger pan must yield once pinch crosses 0.08")
            }
            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .ended)
            guard ctrl.blocksOuterHorizontalPaging else {
                throw TestFailure("Two-finger pan still active after pinch end must keep blocking outer paging")
            }
            tv.handleTwoFingerPanStep(translation: CGPoint(x: -30, y: 0), velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .changed)
            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
            await ViewportDisplayTickBarrier.wait(frames: 4)
            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
                throw TestFailure("Order A: pan ending after pinch must NOT drift/start inertia on mounted window")
            }

            // Order B: 2-finger pan ends BEFORE pinch ends (with fast velocity -600 pt/s).
            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .changed)
            let panAfterPinchB = ctrl.viewportTransform.panOffset
            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 0.90, phase: .ended)
            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .ended)
            await ViewportDisplayTickBarrier.wait(frames: 4)
            guard ctrl.viewportTransform.panOffset == panAfterPinchB else {
                throw TestFailure("Order B: pan ending before pinch must NOT drift/start inertia on mounted window")
            }

            // R4 P1: Simultaneous subthreshold pinch+pan with moving centroid must NOT double-apply
            // translation and must be callback-order independent across subthreshold -> threshold -> cancel.
            var orderResults: [(sub: TerminalViewportTransform, crossed: TerminalViewportTransform, cancelled: TerminalViewportTransform)] = []
            for pinchFirst in [false, true] {
                ctrl.resetViewportZoom()
                _ = tv.adjustViewportPanOffset(deltaX: 100, deltaY: 40)
                let basePan = ctrl.viewportTransform.panOffset
                let c0 = CGPoint(x: 200, y: 120), c1 = CGPoint(x: 180, y: 120), c2 = CGPoint(x: 170, y: 120)
                if pinchFirst {
                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
                } else {
                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
                }
                let subTF = ctrl.viewportTransform
                let gridUnderC1 = subTF.viewToGrid(TerminalPoint(x: Double(c1.x), y: Double(c1.y)))
                guard abs(subTF.panOffset.x - (basePan.x + 20)) <= 0.5, !ctrl.isManualViewportScaleActive else {
                    throw TestFailure("Subthreshold gesture double-applied or zoomed (pinchFirst=\(pinchFirst)): \(subTF)")
                }
                if pinchFirst {
                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
                } else {
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
                }
                let crossedTF = ctrl.viewportTransform
                let mappedC1 = crossedTF.gridToView(gridUnderC1)
                guard ctrl.isManualViewportScaleActive, crossedTF.scale < subTF.scale - 0.05,
                      abs(mappedC1.x - Double(c2.x)) <= 0.5, abs(mappedC1.y - Double(c2.y)) <= 0.5 else {
                    throw TestFailure("Threshold crossing slipped anchor or failed pinch (pinchFirst=\(pinchFirst)): mapped=\(mappedC1) tf=\(crossedTF)")
                }
                tv.handlePinchStep(scale: 0.85, location: c2, phase: .cancelled)
                tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
                let cancelledTF = ctrl.viewportTransform
                guard !ctrl.isManualViewportScaleActive, cancelledTF == subTF else {
                    throw TestFailure("Pinch cancel must restore pre-pinch state (pinchFirst=\(pinchFirst)): \(cancelledTF) vs \(subTF)")
                }
                orderResults.append((subTF, crossedTF, cancelledTF))
            }
            guard orderResults[0].sub == orderResults[1].sub,
                  orderResults[0].crossed == orderResults[1].crossed,
                  orderResults[0].cancelled == orderResults[1].cancelled else {
                throw TestFailure("Simultaneous pinch/pan must be callback-order independent: \(orderResults)")
            }

            // P1 #3 + #4: Writable alt-screen (mouse OFF) from NON-ZERO pan (120, 30): first consumes panY partially
            // with zero arrow writes, then consumes remaining panY + sends arrow-up while preserving panOffset.x == 120!
            let mouseOff = Data("\u{001B}[?1000l\u{001B}[?1002l\u{001B}[?1006l".utf8)
            await tr.inject(.output(.init(bytes: mouseOff, kind: .live, offsets: UInt64(tuiInit.count)..<UInt64(tuiInit.count + mouseOff.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "mouse reporting disabled on alt-screen") {
                !ctrl.state.modes.mouseReportingEnabled && ctrl.state.modes.alternateScreen
            }
            ctrl.resetViewportZoom()
            _ = tv.adjustViewportPanOffset(deltaX: 120, deltaY: 30)
            let startAltPan = ctrl.viewportTransform.panOffset
            let writesBeforeAltScroll = observer.acceptedWrites.count
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .began)
            // Step 1: drag down +20pt consumes panOffset.y (30 -> 10), zero residual arrow writes.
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
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:15:    public static let pinchYieldScaleDelta: Double = 0.08
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:106:        viewportBoundsPoints: TerminalRect,
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:125:            viewportBoundsPoints: viewportBoundsPoints,
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:135:        let lowerBound = 1.0 - pinchYieldScaleDelta
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:136:        let upperBound = 1.0 + pinchYieldScaleDelta
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:137:        return pinchScale.isFinite && (pinchScale < lowerBound || pinchScale > upperBound)
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:19:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:35:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:59:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:78:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:99:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:118:            viewportBoundsPoints: bounds,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:125:        // Two-finger pan yield threshold strictly matches closed interval [0.92, 1.08] without float drift.
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:126:        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.08))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:127:        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.92))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:130:        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.0801))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:131:        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.9199))
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:258:            viewportBoundsPoints: snapshot.layout.viewportBoundsPoints,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:294:            viewportBoundsPoints: shrunkLayout.viewportBoundsPoints, contentInsets: shrunkLayout.contentInsets,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:315:            viewportBoundsPoints: biggerFontLayout.viewportBoundsPoints, contentInsets: biggerFontLayout.contentInsets,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:379:            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:389:            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:424:            viewportBoundsPoints: largerLayout.viewportBoundsPoints, contentInsets: insets,
.build/test-all/20261226-010159-98278/summary.txt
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
Reviewed HEAD `ddd0b664`, the working-tree diff, all seven new Swift files, Round 2 findings, §三, repository rules and Apple Design guidance. Coordinator approval #44 is accepted. No files modified.
| P2 #6 — Whitelist | **Closed** | Coordinator approval #44 covers the expanded scope. |
## Coordinator Scope Approvals (#44)
The coordinator explicitly approved (`#44`):
2. Authoritative spec: `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, `.agents/skills/apple-design/SKILL.md`, and Coordinator #44 approval (covering `TerminalRenderSurfaceMailbox.swift` `.simulator` snapshot publish parity + expanded C file list).

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "head -18 .build/test-all/20261226-010159-98278/summary.txt; sed -n '110,120p' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift; sed -n '228,249p' App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift; grep -A7 'explicitly approved' docs/refactor/dispatch/TERM-size-C-review3-codex.md; git diff --check HEAD 2>/dev/null; echo check="'$?; git diff HEAD -- '"'*Mailbox.swift' 2>/dev/null" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-CdhhWS/checkout'...
fatal: early EOF
 succeeded in 3867ms:
# AirTTY test-all summary
运行目录: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710/.build/test-all/20261226-010159-98278
命令: ./scripts/test-all.sh --only standards,swift,ios
开始: 2026-12-26 01:01:59    结束: 2026-12-26 01:04:58    总耗时: 2m59s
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
        let safeStart = min(1.0, max(1e-4, startEffectiveScale.isFinite ? startEffectiveScale : 1.0))
        let safePinch = (pinchScale.isFinite && pinchScale > 0) ? pinchScale : 1.0
        let floorScale = minManualViewportScale(forFontPointSize: fontPointSize)
        let targetScale = min(1.0, max(floorScale, safeStart * safePinch))

        let ax = contentInsets.leading
        let ay = contentInsets.top
        let desiredPanX = ax + (startGridAnchor.x - ax) * targetScale - anchorPoint.x
        let desiredPanY = ay + (startGridAnchor.y - ay) * targetScale - anchorPoint.y

        let transform = TerminalViewportTransform.compute(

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
The coordinator explicitly approved (`#44`):
1. The 4-line parity fix in `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift:245-266` (`handleNonScreenCompletion` captures `(newlyPublished, box.onPresentedSnapshot)` inside `storage.withLock` and invokes `observer?(published)` strictly outside the lock on `event.kind == .simulator`, matching `handleGPUPresented`).
2. Expanded C whitelist covering the 4 existing iOS test files (`MobileIOSFeatureVerificationSuite.swift`, `+SessionContractTests.swift`, `+RecoveryUIAndParityTests.swift`, `MobileTerminalSessionControllerTests.swift`) and the 5 sibling `<= 500L` split files (`MobileTerminalViewportGeometry.swift`, `MobileTerminalView+ViewportTransform.swift`, `MobileTerminalSessionCoreBridge+Viewport.swift`, `TerminalSessionStateControls+FeedbackBars.swift`, `MobileTerminalViewportScalingTests+UI.swift`).

## Round 2 Redesign — Verify Every P1 & P2 Closure Structurally

1. **R2 P1 #1 & #2 (Single-owner cursor reveal — zero piggybacking on `Core.inputFollowRequested`)**:
   - Verify `TerminalSessionPlatformCallbacks.inputFollowRequested` in `MobileTerminalSessionController.swift` ONLY calls `bridge.resetSubrowOffsetAtomically()`.
check=0
diff --git a/Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift b/Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
index 46fa80bc..aa1ea0ea 100644
--- a/Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
+++ b/Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
@@ -239,13 +239,14 @@ final class TerminalSurfaceMailbox: Sendable {
 
     func handleNonScreenCompletion(_ event: TerminalGPUNonScreenCompletionEvent, diagnostics: TerminalRenderDiagnostics) {
         let id = event.token.submissionID
-        let out = storage.withLock { box -> (eligible: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?) in
+        let out = storage.withLock { box -> (eligible: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, published: TerminalPresentedSnapshot?, observer: (@Sendable (TerminalPresentedSnapshot) -> Void)?) in
             let (snapshot, presSp) = box.submissionRecords.takePresentation(id)
-            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else { return (false, presSp, nil) }
+            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else { return (false, presSp, nil, nil, nil) }
+            var newlyPublished: TerminalPresentedSnapshot?
             if event.succeeded {
                 box.lastNonScreenSuccessID = max(box.lastNonScreenSuccessID, id)
                 if event.kind == .simulator, let snapshot, event.token.sceneRevision >= box.publishedSceneRevision {
-                    box.publishedSnapshot = snapshot; box.publishedSceneRevision = event.token.sceneRevision
+                    box.publishedSnapshot = snapshot; box.publishedSceneRevision = event.token.sceneRevision; newlyPublished = snapshot
                 }
             }
             if var rec = box.submissionRecords[id] {
@@ -258,12 +259,13 @@ final class TerminalSurfaceMailbox: Sendable {
                 rec.correlation.gpuEndTime = event.gpuEndTime ?? rec.correlation.gpuEndTime
                 box.submissionRecords[id] = rec
             }
-            return (true, presSp, box.submissionRecords[id])
+            return (true, presSp, box.submissionRecords[id], newlyPublished, newlyPublished != nil ? box.onPresentedSnapshot : nil)
         }
         if let sp = out.presSp { diagnostics.signposter.endInterval(.presented, sp.state) }
         if out.eligible {
             diagnostics.recordNonScreenCompletion(event: event)
             if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
+            if let published = out.published { out.observer?(published) }
         }
     }
 

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'files=($(git ls-files -mo --exclude-standard -- '"'*.swift' 2>/dev/null)); echo "'$#files; wc -l $files | grep -E '"'"'^ *[45][0-9][0-9] |total'"'; grep -nE 'catch|Task\\.(yield|sleep)|try\\?' "'$files | grep '"'catch' | head -15; git diff HEAD -- '*.swift' 2>/dev/null | grep -E '"'^'"\\+.*(catch|Task\\.(yield|sleep)|try\\?)'; grep -nE 'catch|Task\\.(yield|sleep)|try\\?' "'$(git ls-files -o --exclude-standard -- '"'*.swift' 2>/dev/null); grep -E 'PASS|179|312|1256' .build/test-all/latest/summary.txt | tail -12" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
hook: PostToolUse
 succeeded in 5849ms:
30
     465 App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift
     500 App/iOS/Testing/MobileTerminalViewportScalingTests.swift
     433 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift
     449 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift
     496 App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
     473 App/iOS/MobileTerminalSessionController.swift
     425 App/iOS/Terminal/MobileFullScreenTerminalView.swift
     464 App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift
     420 App/iOS/Terminal/TerminalSessionPage.swift
     420 App/iOS/Terminal/TerminalSessionStateControls.swift
     411 App/iOS/Terminal/TerminalSessionStatePresentation.swift
     418 App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
     424 App/iOS/Testing/MobileTerminalSessionControllerTests.swift
     487 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift
     418 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift
     469 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift
     487 Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
     457 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalHostContractsTests.swift
     483 Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalMetalHostTests.swift
   11814 total
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:33:            } catch {
App/iOS/Terminal/MobileFullScreenTerminalView.swift:168:                                catch { presentationState.showTransientFeedback(TerminalStore.managementError(error), for: id) }
App/iOS/Terminal/TerminalSessionPage.swift:413:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:87:            } catch {
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:100:            } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift:368:        } catch {
App/iOS/Testing/MobileTerminalSessionControllerTests.swift:43:            } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:277:        } catch {
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift:290:        } catch {
App/iOS/Testing/MobileTerminalViewportScalingTests.swift:33:            } catch {
Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift:331:        let revealedCaret = try XCTUnwrap(revealed.presentedSnapshot.preeditGeometry?.insertionCaretRect)
data-isolation    PASS         0      2026-12-26 01:02:06  0m02s    
unwired-hooks     PASS         0      2026-12-26 01:02:08  0m00s    未接线钩子检查
go-file-size      PASS         0      2026-12-26 01:02:08  0m00s    Go 文件行数检查
swift-sshmonkit   PASS         0      2026-12-26 01:02:08  1m44s    swift test SSHMonKit
swift-swiftterm   PASS         0      2026-12-26 01:03:52  0m21s    swift test SwiftTerm
ios-build         PASS         0      2026-12-26 01:04:13  0m18s    iOS 与 Widget 构建
ios-tests         PASS         0      2026-12-26 01:04:31  0m27s    iOS / iPadOS 模拟器验证套件（iPhone + iPad）
required-tests    PASS         0      2026-12-26 01:04:58  0m00s    必跑真实进程用例
ios-tests: 通过 179，失败 0，跳过 0
swift-sshmonkit: 通过 1256，失败 0，跳过 2
swift-swiftterm: 通过 312，失败 0，跳过 7
PASS          swift-sshmonkit SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd

hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "sed -n '31,37p' App/iOS/Testing/MobileTerminalViewportScalingTests.swift; grep -c '"'^'"' App/iOS/Testing/MobileTerminalViewportScalingTests.swift; grep -n 'pinchFallbackAnchorPoint = viewPoint\\|didChangePinchScale: 1.0' Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-c-96c38710
 succeeded in 0ms:
                    link.add(to: .main, forMode: .common)
                }
            } catch {
                assertionFailure("Unconditional frame wait cannot throw: \(error)")
            }
        }

500
356:                pinchFallbackAnchorPoint = viewPoint
362:                pinchFallbackAnchorPoint = viewPoint
374:                        pinchFallbackAnchorPoint = viewPoint
382:                eventReceiver?.hostView(self, didChangePinchScale: 1.0, anchorPoint: pinchFallbackAnchorPoint, phase: .began)

hook: PostToolUse
hook: PostToolUse Completed
codex
**Verdict: APPROVE**  
**P0: 0 | P1: 0 | P2: 0**

Both Round 5 findings are closed at HEAD `ddd0b664` with the current uncommitted changes.

## Round 5 closure verification

| Finding | Result | Evidence |
|---|---|---|
| P1 — Threshold-crossing centroid handoff | **CLOSED** | `MobileTerminalView+ViewportTransform.swift:370–385` preserves the previous centroid and forwards synthetic `.began` before `.changed`. |
| P1 — Callback-order independence | **CLOSED** | `MobileTerminalViewportScalingTests.swift:327–376` verifies projected anchor accuracy and exact equality of all three transforms across both orders. |
| P1 — Cancellation rollback | **CLOSED** | `MobileTerminalSessionCoreBridge+Viewport.swift:229–239` restores the original manual scale and pan offset. |
| P2 — Exact IEEE-754 threshold boundaries | **CLOSED** | `MobileTerminalViewportGeometry.swift:134–137` uses direct endpoint comparisons. All four boundary cases are asserted in `MobileTerminalViewportGeometryTests.swift:125–131`. |

### R5 counterexample replay

Under the specified unclamped, zero-inset conditions, static execution tracing produces identical results for both callback orders.

| State | Pan first | Pinch first |
|---|---:|---:|
| Initial pan X | 100 | 100 |
| Subthreshold pan X | 120 | 120 |
| Crossing pan X | 85 | 85 |
| Projected centroid X | 170 | 170 |
| Anchor slip | **0.0 pt** | **0.0 pt** |
| Cancelled pan X | 120 | 120 |
| Cancelled manual scale | `nil` | `nil` |

The crossing calculation is `(120 + 180) × 0.85 − 170 = 85`. The regression test now explicitly checks projected anchor accuracy within 0.5 pt on both axes.

### Threshold boundaries

| Scale | Expected yield | Verified |
|---:|---|---|
| 0.9199 | `true` | PASS |
| 0.92 | `false` | PASS |
| 1.08 | `false` | PASS |
| 1.0801 | `true` | PASS |

## Final hygiene

| Check | Result |
|---|---|
| Forbidden source directories unchanged | PASS |
| Coordinator #44 expanded scope | PASS |
| Apple rendering changes | PASS — approved mailbox only |
| Swift file sizes | PASS — 30 files, maximum exactly 500 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| New `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Unwired hooks | Recorded PASS |
| Latest selected test checks | PASS — zero failures |
| Full dual-track acceptance | **Unverified** |

Latest recorded evidence: `.build/test-all/20261226-010159-98278/summary.txt`

| Suite | Passed | Failed | Skipped |
|---|---:|---:|---:|
| iOS | 179 | 0 | 0 |
| SwiftTerm | 312 | 0 | 7 |
| SSHMonKit | 1,256 | 0 | 2 |

The latest run exited successfully. Its official conclusion remains **PARTIAL** because it selected `--only standards,swift,ios` on the direct track.

**Round 6 code-review closure approved.** No outstanding review findings. Full repository acceptance remains separate from this approval.

No files were modified and no tests were rerun during this read-only review.
hook: Stop
hook: Stop Completed
tokens used
36,299
**Verdict: APPROVE**  
**P0: 0 | P1: 0 | P2: 0**

Both Round 5 findings are closed at HEAD `ddd0b664` with the current uncommitted changes.

## Round 5 closure verification

| Finding | Result | Evidence |
|---|---|---|
| P1 — Threshold-crossing centroid handoff | **CLOSED** | `MobileTerminalView+ViewportTransform.swift:370–385` preserves the previous centroid and forwards synthetic `.began` before `.changed`. |
| P1 — Callback-order independence | **CLOSED** | `MobileTerminalViewportScalingTests.swift:327–376` verifies projected anchor accuracy and exact equality of all three transforms across both orders. |
| P1 — Cancellation rollback | **CLOSED** | `MobileTerminalSessionCoreBridge+Viewport.swift:229–239` restores the original manual scale and pan offset. |
| P2 — Exact IEEE-754 threshold boundaries | **CLOSED** | `MobileTerminalViewportGeometry.swift:134–137` uses direct endpoint comparisons. All four boundary cases are asserted in `MobileTerminalViewportGeometryTests.swift:125–131`. |

### R5 counterexample replay

Under the specified unclamped, zero-inset conditions, static execution tracing produces identical results for both callback orders.

| State | Pan first | Pinch first |
|---|---:|---:|
| Initial pan X | 100 | 100 |
| Subthreshold pan X | 120 | 120 |
| Crossing pan X | 85 | 85 |
| Projected centroid X | 170 | 170 |
| Anchor slip | **0.0 pt** | **0.0 pt** |
| Cancelled pan X | 120 | 120 |
| Cancelled manual scale | `nil` | `nil` |

The crossing calculation is `(120 + 180) × 0.85 − 170 = 85`. The regression test now explicitly checks projected anchor accuracy within 0.5 pt on both axes.

### Threshold boundaries

| Scale | Expected yield | Verified |
|---:|---|---|
| 0.9199 | `true` | PASS |
| 0.92 | `false` | PASS |
| 1.08 | `false` | PASS |
| 1.0801 | `true` | PASS |

## Final hygiene

| Check | Result |
|---|---|
| Forbidden source directories unchanged | PASS |
| Coordinator #44 expanded scope | PASS |
| Apple rendering changes | PASS — approved mailbox only |
| Swift file sizes | PASS — 30 files, maximum exactly 500 lines |
| New `Task.yield()` / `Task.sleep` | PASS — zero |
| New `try?` / empty `catch` | PASS — zero |
| `git diff --check` | PASS |
| Unwired hooks | Recorded PASS |
| Latest selected test checks | PASS — zero failures |
| Full dual-track acceptance | **Unverified** |

Latest recorded evidence: `.build/test-all/20261226-010159-98278/summary.txt`

| Suite | Passed | Failed | Skipped |
|---|---:|---:|---:|
| iOS | 179 | 0 | 0 |
| SwiftTerm | 312 | 0 | 7 |
| SSHMonKit | 1,256 | 0 | 2 |

The latest run exited successfully. Its official conclusion remains **PARTIAL** because it selected `--only standards,swift,ios` on the direct track.

**Round 6 code-review closure approved.** No outstanding review findings. Full repository acceptance remains separate from this approval.

No files were modified and no tests were rerun during this read-only review.
