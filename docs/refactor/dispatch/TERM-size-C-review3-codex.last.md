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

**Approval condition:** Resolve the two cursor-reveal defects and establish exactly-once paste verification. The remaining Round 2 ownership, residual-scroll, scope and mailbox fixes can stand.