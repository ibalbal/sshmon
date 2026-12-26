# TERM-size-C Adversarial Code Review Prompt (Round 2)

You are performing Round 2 of a strict, read-only adversarial code review of **TERM-size-C** in this worktree (`swarm-term-size-c-96c38710`, now cleanly merged with approved `TERM-size-B` tip `4eb30fc9`).

Do NOT edit any files. Inspect `git diff HEAD -- App/ Packages/` plus all 7 new C Swift files:
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift`
- `App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift`
- `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`
- `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift`

Also review Round 1 findings in `docs/refactor/dispatch/TERM-size-C-review1-codex.last.md`, `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, and `.agents/skills/apple-design/SKILL.md`.

## Round 1 Findings — Verify Every Fix Structurally

1. **R1 P1 #1 (Simultaneous pinch + 2-finger pan zero-rebound & single interactive gesture activity owner)**:
   - Verify `isPinchGestureActive`, `isTwoFingerViewportPanActive`, `pinchClaimedActiveMultitouch` in `MobileTerminalView+ViewportTransform.swift`.
   - Verify that when pinch exceeds `0.08` and ends BEFORE 2-finger pan ends with nonzero velocity (`-600 pt/s`), pan ignores post-pinch deltas AND suppresses kinetic inertia (zero rebound), and clears ownership only when both recognizers finish.
   - Verify `MobileTerminalSessionCoreBridge+Viewport.swift` no longer emits independent `didChangeInteractiveGestureActive` transitions — `MobileTerminalView.syncInteractiveGestureActiveState()` is the sole owner.

2. **R1 P1 #2 (5pt manual zoom floor under keyboard font shrink `Cmd−` / Dynamic Type / appearance changes)**:
   - Verify `MobileTerminalViewportGeometry.normalizeManualViewportScale(_:fontPointSize:)` is applied in `MobileTerminalSessionCoreBridge.reconcileCanonicalViewportTransform(...)`, `applyViewportTransformUpdate(...)`, and `MobileTerminalView.viewportTransform`.
   - Trace 16pt -> pinch to `5/16 = 0.3125` -> `Cmd−` down to 12pt -> verify effective display font size remains `>= 5.0 pt` with recomputed legal pan bounds and zero remote resize.

3. **R1 P1 #3 (Vertical alt-screen scrolling residual delta)**:
   - Verify `MobileTerminalView+SelectionAndSearch.swift` removed the faulty middle `.viewportPan` branch for alt-screen vertical drags so vertical drags always consume `panOffset.y` first and route residual delta to scrollback or writable alt-screen arrow keys (while read-only observers still discard remote residuals).

4. **R1 P1 #4 & #5 (Coherent, idempotent cursor reveal across ALL input paths + post-presentation reveal)**:
   - Verify `MobileTerminalViewportGeometry.logicalInsertionGridRect(in:)` + `panOffsetToRevealLogicalInsertionPoint(in:currentTransform:)` converts cursor to grid space and projects through live `currentTransform` (single coherent generation, 100% idempotent on repeated input before Metal presents next frame).
   - Verify `MobileTerminalView.viewportTransform` uses coherent `lastAppliedLayout` + `lastAppliedTransform` rather than mixing stale `presentedSnapshot` cell metrics with newer transform bounds.
   - Verify reveal covers software keyboard (`insertText`/`deleteBackward`/`sendSpecialKey`), IME (`setMarkedText`), hardware keyboard (`emitKey`), single-line paste (`Core.inputFollowRequested` -> `bridge.handleAcceptedInputFollow()`), and confirmed multiline paste (ONLY after `deliver(...)` returns `.written`, never pre-confirmation).
   - Verify `pendingRevealAfterInput` + `revealBaselineAnchor` reveals after cursor-moving snapshot presentation, and is cleared on manual pan/pinch so unrelated remote output never fights manual browsing.

5. **R1 P1 #6 (Scaled teardrop selection handle visual stem vs `>= 44×44 pt` touch target)**:
   - Verify `MobileTerminalViewportGeometry.SelectionHandleLayout` cleanly separates `touchFrame` (`>= 44×44 pt`) from `stemRect` (exact scaled row height) and `knobCenter`/`knobRadius`, and `MobileSelectionHandleView.draw(_:)` renders `localStemRect` and `localKnobCenter` inside `touchFrame`.

6. **R1 P1 #7 (Compact mismatch header layout on narrow 390pt iPhone / 320pt Split View / `xxLarge` Dynamic Type)**:
   - Verify `TerminalSessionHeaderBar` in `TerminalSessionStateControls.swift` ends `ViewThatFits` with `compactWrappedLayout` (wrapping status text + dedicated actions row with `>= 44×44 pt` `"适应屏幕"` & `"接管控制"`, zero horizontal overflow) while wide iPad 1210pt stays `<= 72pt`.
   - Verify `TerminalSessionStateControls.swift` is `<= 500` lines (`TerminalOSC52ClipboardBar` & `TerminalTransientFeedbackBar` extracted to `TerminalSessionStateControls+FeedbackBars.swift`).

7. **R1 P2 #8, #9, #10**:
   - Single consolidated `reconcileCanonicalViewportTransform` in bridge; `bind`/`unbindRenderSource` route viewport reset via `resetSessionScopedViewportTransform()` -> `hostViewDidRequestResetViewportZoom`.
   - Deterministic tests in `MobileTerminalViewportGeometryTests.swift`, `MobileTerminalViewportScalingTests.swift`, and `MobileTerminalViewportScalingTests+UI.swift` exercise all newly fixed behaviors (writable TUI 1-finger mouse drag, alt-screen residual, pinch-ends-before-pan zero-rebound, `Cmd−` 5pt floor, idempotent repeated reveal, post-confirmation multiline paste reveal, `caretRect` + `firstRect` + scaled `hitTest`, real `headerBar.performTakeoverAction()` & `performResetViewportZoomAction()`, narrow 390pt/320pt `xxLarge` fit, and iPad 1210pt `<= 72pt`).
   - Note: `./scripts/test-all.sh --only standards,swift,ios` already ran and passed 100% (`.build/test-all/20261226-000359-22345/summary.txt`: `apple-standards`, `data-isolation`, `unwired-hooks`, `go-file-size`, `swift-sshmonkit` 1256/1256, `swift-swiftterm` 311/311, `ios-build`, `ios-tests` 179/179 on iPhone + iPad, `required-tests` PASS).
   - Scope check: zero edits to `mesh/`, `Packages/SSHMonKit/`, `App/macOS/`, `Packages/SwiftTerm/Sources/SwiftTerm/Mac/`, or `Packages/SwiftTerm/Sources/SwiftTerm/Apple/`.

## Required Output Format
Start with **Verdict**: `APPROVE` or `REQUEST_CHANGES`, followed by `P0: <n> | P1: <n> | P2: <n>`.
List exact `file:line` for any remaining issues, or confirm clean structural closure for every R1 item.
