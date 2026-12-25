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