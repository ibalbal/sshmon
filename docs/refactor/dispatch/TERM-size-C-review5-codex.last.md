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