# TERM-size-C Adversarial Code Review Prompt (Round 1)

You are performing a strict, read-only adversarial code review of **TERM-size-C** in this worktree (`swarm-term-size-c-96c38710`, base merge commit `e2035609` containing `TERM-size-A` `b79f3165` + `TERM-size-B` `b887e272`).

Do NOT edit any files. Inspect the actual working tree diff (`git diff HEAD -- App/ Packages/`) and all 5 new Swift files:
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift`
- `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`

Also read `/tmp/airtty-term-size-bc-final-specs.md` (§三), `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, and `.agents/skills/apple-design/SKILL.md`.

## Audit Checklist (Hunt for Counterexamples, Races, Leaks, Patches & Spec Gaps)

1. **Scope & Boundary Isolation**:
   - Confirm ZERO edits to Go (`mesh/**`), `Packages/SSHMonKit/**`, `App/macOS/**`, `Packages/SwiftTerm/Sources/SwiftTerm/Mac/**`, or shared `Packages/SwiftTerm/Sources/SwiftTerm/Apple/**`.
   - Confirm every modified/new Swift file is strictly `<= 500` lines.
   - Confirm deleted old paths (`physicalPixels(for:)`, unscaled `cellMetrics.heightPoints` handle alignment) have zero remaining callers.

2. **Single Owner & Zero Patches (`AGENTS.md` #8 / `AGY-CODE-RULES.md`)**:
   - `MobileTerminalSessionCoreBridge` uniquely owns `TerminalPresentationState`; `TerminalSessionCore` uniquely owns authoritative `gridSize`; `MobileTerminalViewportGeometry` + `TerminalViewportTransform` uniquely own scaling/pinch/handle/paging math.
   - Zero `objc_setAssociatedObject`, zero UIKit swizzling, zero `*ForTesting` helpers or test-only branches in production code, zero `try?` / empty `catch`, zero `Task.yield()` / `Task.sleep` loops in tests.
   - Check for subtle stale-state bugs: e.g. what happens across `bind`/`unbind`, font size changes, view frame resize/rotation, keyboard show/hide, remote grid shrink/grow, switching sessions/tabs, or iPad Split View resize?
   - Check `@Observable` reactivity: does the iOS mismatch banner (`hasViewportSizeMismatch`) and manual-zoom reset button (`showsResetViewportZoom`) and `blocksOuterHorizontalPaging` react immediately on view resize, font zoom, pan, pinch, and `.outputSize`?

3. **iOS Auto-Fit, Manual Pinch & Pan Semantics**:
   - Auto-fit floor `9.0 pt` (`minReadableFontPointSize`); small grids fitting viewport stay 1:1 top-left aligned with zero panning.
   - Manual pinch down to `5.0 pt` floor (`[5.0 / fontPt, 1.0]`): anchor-preserving within `[0, maxPan]`, clamped outside, zero-pan once content fits, cancel restores exact start `(manualViewportScale, panOffset)`, zero remote resize, zero rebound on `.ended`.
   - Matched writable sessions with no manual scale keep existing `temporaryFontSizeOffset` font-size pinch.
   - `resetViewportZoom()` clears `manualViewportScale` and `panOffset`, cancels inertia, and restores auto-fit.
   - Check edge cases: what if user pinches while `presentedSnapshot == nil` vs `!= nil`? What if user changes font size via keyboard shortcut `Cmd+` / `Cmd-` / `Cmd+0` while `manualViewportScale != nil`? What if `panOffset` becomes out-of-range after rotation/resize/grid shrink?

4. **Touch Gestures, Mouse Reporting & `TabView(.page)` Arbitration**:
   - Read-only observer (`!interactionContext.isWritable`) NEVER activates remote mouse reporting or sends mouse/wheel/arrow-key events; always pans/scrolls locally with 1 finger.
   - Writable TUI with mouse reporting ON + oversized canvas uses 2-finger pan (`twoFingerPanGesture`, min=2, max=2) for local 2D `.viewportPan`, cancels kinetic inertia, yields to pinch when `|pinchScale - 1.0| > 0.08`, and blocks outer `TabView(.page)` (`MobileFullScreenTerminalView.swift` `.scrollDisabled(session.blocksOuterHorizontalPaging)`).
   - Check simultaneous 2-finger pan + pinch interaction carefully! Does pinch ending/beginning or 2-finger pan yielding leave `isTwoFingerViewportPanActive` or `blocksOuterHorizontalPaging` or `isInteractiveGestureActive` stuck?
   - Horizontal pan at mid-canvas blocks outer `TabView(.page)`; edges release ONLY for outward swipes.
   - Vertical drag consumes `panOffset.y` first before handing residual to scrollback / alt-screen; `scrollByPixelDelta` divides screen `dyPoints` by `viewportTransform.scale` for 1:1 tracking; `UIAccessibility.isReduceMotionEnabled` disables kinetic inertia; selection edge auto-scroll pans horizontally too.

5. **Teardrop Handles, IME, SGR-Pixel Mouse & VoiceOver**:
   - Teardrop handles derive height/alignment from scaled `startRect.height`/`endRect.height` with `>= 44×44 pt` hit targets.
   - `ensureInsertionPointVisible()` uses unclipped logical cursor rect (`logicalInsertionRect(in:)`) even when IME clamps `preeditGeometry.insertionCaretRect`, and is called on `setMarkedText`/`insertText`/`deleteBackward`/`sendSpecialKey`. What about `requestPaste` or hardware keyboard `pressesBegan`? Check!
   - SGR-Pixel mouse coordinates route strictly via `presentedSnapshot?.mouseCoordinates(atViewPoint:)`.
   - VoiceOver `MobileTerminalAccessibilityCacheKey` includes `viewportTransform` so VoiceOver updates on zoom/pan.

6. **Banners, Actions & Apple HIG (`0 Critical / 0 High`)**:
   - Observer mismatch: `"远端尺寸 \(cols)×\(rows)（由 \(holder) 控制）"` / `"只读旁观"` / `"共享旁观"` + wired `"接管控制"` (`requestControl()`).
   - Constrained writable mismatch: `"实际尺寸 \(cols)×\(rows)"` (no takeover button).
   - Manual zoom active: wired `"适应屏幕"` (`resetViewportZoom()`), `>= 44×44 pt`, Dynamic Type, High Contrast, Reduce Motion, iPad 1210pt header `<= 72 pt`, zero fake buttons.

## Required Output Format
Start with **Verdict**: `APPROVE` or `REQUEST_CHANGES`, followed by counts `P0: <n> | P1: <n> | P2: <n>`.
For every finding, provide exact `file:line`, concrete failure scenario / counterexample, and the clean structural fix.
