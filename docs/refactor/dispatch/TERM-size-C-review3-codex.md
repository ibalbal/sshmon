# TERM-size-C Adversarial Code Review Prompt (Round 3)

You are performing Round 3 of a strict, read-only adversarial code review of **TERM-size-C** in this worktree (`swarm-term-size-c-96c38710`, merged on top of approved `TERM-size-B` tip `4eb30fc9`).

Do NOT edit any files. Inspect `git diff HEAD -- App/ Packages/` and all 7 new Swift files:
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift`
- `App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift`
- `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`
- `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift`

Also read `docs/refactor/dispatch/TERM-size-C-review2-codex.last.md`, `/tmp/airtty-term-size-bc-final-specs.md` §三, `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md`, and `.agents/skills/apple-design/SKILL.md`.

## Coordinator Scope Approvals (#44)
The coordinator explicitly approved (`#44`):
1. The 4-line parity fix in `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift:245-266` (`handleNonScreenCompletion` captures `(newlyPublished, box.onPresentedSnapshot)` inside `storage.withLock` and invokes `observer?(published)` strictly outside the lock on `event.kind == .simulator`, matching `handleGPUPresented`).
2. Expanded C whitelist covering the 4 existing iOS test files (`MobileIOSFeatureVerificationSuite.swift`, `+SessionContractTests.swift`, `+RecoveryUIAndParityTests.swift`, `MobileTerminalSessionControllerTests.swift`) and the 5 sibling `<= 500L` split files (`MobileTerminalViewportGeometry.swift`, `MobileTerminalView+ViewportTransform.swift`, `MobileTerminalSessionCoreBridge+Viewport.swift`, `TerminalSessionStateControls+FeedbackBars.swift`, `MobileTerminalViewportScalingTests+UI.swift`).

## Round 2 Redesign — Verify Every P1 & P2 Closure Structurally

1. **R2 P1 #1 & #2 (Single-owner cursor reveal — zero piggybacking on `Core.inputFollowRequested`)**:
   - Verify `TerminalSessionPlatformCallbacks.inputFollowRequested` in `MobileTerminalSessionController.swift` ONLY calls `bridge.resetSubrowOffsetAtomically()`.
   - Verify confirmed multiline paste (`MobileTerminalSessionController+BridgeAndPreview.swift`) reveals EXCLUSIVELY on `case .written = result` (never while suspended, never on `.rejected(.notSent)` or unconfirmed).
   - Verify single-line paste (`handlePasteRequest`) reveals directly when writable (works in alternate screen AND regardless of `scrollToBottomOnInput`).
   - Verify keyboard/IME (`insertText` after shortcut dispatch, `deleteBackward`, `sendSpecialKey`, `emitKey`, `setMarkedText`) reveal cleanly; `resetViewportZoom` routes uniformly through `hostView.resetViewportZoom()` clearing `pendingRevealAfterInput` so stale IME reveal never undoes `"适应屏幕"`.

2. **R2 P1 #3 (Cross-layout coherent cursor reveal)**:
   - Verify `MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(in:currentLayout:currentClipRect:currentTransform:gridCols:gridRows:)` uses `currentLayout` metrics (`lastAppliedLayout`) and `currentClipRect` (`currentLayout.effectiveClipRect(transformClip: lastAppliedTransform.clipRect)`), NOT stale `snapshot.layout.cellMetrics` or stale `snapshot.clipRect`.
   - Verify `MobileTerminalView.handlePresentedSnapshotDidUpdate()` handles both post-input cursor movement (`anchorMoved`) and layout catch-up without fighting manual browsing (`pendingRevealAfterInput` cleared on pan/pinch/reset).

3. **R2 P1 #4 (Alternate-screen vertical residual scroll preserves horizontal browsing)**:
   - Verify `handleAlternateScreenVerticalScroll` calls `emitKey(..., revealCursor: false)` so scroll-synthesized arrow keys never trigger keyboard cursor reveal or move `panOffset.x`.

4. **R2 P2 #5 (All 8 deterministic verification gaps closed)**:
   - Verify `MobileTerminalViewportGeometryTests.swift`, `MobileTerminalViewportScalingTests.swift`, and `MobileTerminalViewportScalingTests+UI.swift` cover:
     - Mounted `UIWindow` (`window != nil`) zero-rebound across BOTH recognizer ending orders (pinch-first and pan-first) with `-600 pt/s` velocity.
     - Mounted real `MobileFullScreenTerminalView` (`TabView(.page)`) verifying ancestor `pagingScrollView.panGestureRecognizer` failure requirement (`shouldBeRequiredToFailBy`) and `blocksOuterHorizontalPaging` mid-canvas vs edges.
     - `Cmd−` 5pt floor check awaiting `applyCurrentConfiguration()` before verifying zero remote resize.
     - Post-presentation reveal when key input moves cursor from visible col 10 to off-screen (row 30, col 150) — enabled by `TerminalRenderSurfaceMailbox.swift` `.simulator` parity fix.
     - Cross-layout shrink (`780pt -> 390pt`) AND font metric increase before GPU presentation.
     - Gated `GatedDeliveryTransport` suspended-write -> rejected (0 reveal) -> suspended-write -> `.written` (1 reveal) + alternate-screen single-line paste reveal.
     - Writable TUI 1-finger drag verifying actual SGR press (`\u{001B}[<0;`), drag (`\u{001B}[<32;`), and release (`m`) payloads.
     - Writable alt-screen vertical drag from non-zero `panOffset = (120, 30)`: partial vertical consumption (0 arrows) -> remaining consumption + arrow-up key while `panOffset.x` stays `120`.

5. **Hygiene & Lock Audit**:
   - Confirm `TerminalRenderSurfaceMailbox.handleNonScreenCompletion` invokes `out.observer?(published)` strictly outside `storage.withLock`.
   - Confirm zero edits to `mesh/`, `Packages/SSHMonKit/`, `App/macOS/`, `Packages/SwiftTerm/Sources/SwiftTerm/Mac/`.
   - Confirm every modified/new Swift file is strictly `<= 500` lines, zero `Task.yield()`/`Task.sleep` in tests, zero `try?`/empty `catch`, `unwired-hooks` PASS.

## Required Output Format
Start with **Verdict**: `APPROVE` or `REQUEST_CHANGES`, followed by `P0: <n> | P1: <n> | P2: <n>`.
List exact `file:line` for any remaining issues, or confirm clean structural closure for every R2 item.
