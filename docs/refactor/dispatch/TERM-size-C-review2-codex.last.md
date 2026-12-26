**Verdict: REQUEST_CHANGES**

**P0: 0 | P1: 4 | P2: 2**

Reviewed HEAD `ddd0b664`, the working-tree diff, all seven new Swift files, Round 1 findings, §三, repository rules, and the Apple design skill. No files modified.

## P1 — Remaining functional defects

### 1. Confirmed multiline paste can reveal before `.written`

**Locations**
- `App/iOS/MobileTerminalSessionController.swift:220`
- `App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:52–55`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDelivery.swift:70–81`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputs.swift:121–129`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:264`

The explicit `.written` check is correct, but a second reveal path remains.

Core schedules `inputFollowRequested` when the parser accepts the delivery into the write queue. Transport completion occurs later. The new callback invokes `handleAcceptedInputFollow()` immediately.

Consequently, a confirmed paste can move the viewport while transport delivery is pending, even if delivery subsequently returns `.rejected(.notSent)`. Successful delivery can also trigger reveal twice.

**Required fix:** Establish one reveal owner for confirmed delivery. Verify with a suspended transport write, followed separately by rejection and success.

### 2. Single-line paste still bypasses reveal in alternate-screen applications

**Locations**
- `App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:30–33,87–89`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputs.swift:59–66,95–98,128–129`

Single-line paste relies exclusively on Core's input-follow callback. Core suppresses that callback when:

- The current buffer is the alternate screen.
- `scrollToBottomOnInput` is disabled.

A writable oversized TUI can therefore accept a single-line paste while its cursor remains outside the visible viewport.

**Required fix:** Separate accepted-input cursor visibility from scrollback-follow policy. Preserve the existing scrollback preference while covering alternate-screen paste.

### 3. Cursor reveal still mixes geometry generations after layout changes

**Locations**
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift:233–246,257–263`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:140–170`

Repeated reveal against an unchanged layout is now idempotent. However, `logicalInsertionGridRect` still calculates point coordinates using the presented snapshot's cell metrics, and the reveal calculation prefers the snapshot's old `clipRect`.

**Counterexample:** The viewport shrinks from 780 pt to 390 pt before Metal presents the new layout. A cursor projected at x=500 remains inside the old clip rectangle, so reveal performs no horizontal adjustment. The subsequent frame has the same logical input anchor, preventing the pending reveal from correcting it.

Font changes introduce the equivalent stale-cell-metrics problem.

**Required fix:** Resolve the logical cursor against current layout metrics and current clipping geometry, or defer reveal until a matching layout generation presents. Test both viewport shrink and font changes before presentation.

### 4. Alternate-screen residual scrolling can undo manual browsing

**Locations**
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:213–227,280–295`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift:376–379`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift:140–145`

The faulty vertical `.viewportPan` classification has been removed correctly. A new interaction remains between residual scrolling and cursor reveal.

When a writable alternate-screen drag reaches its vertical boundary with mouse reporting disabled, the residual generates arrow keys through `emitKey`. Every generated arrow immediately requests cursor reveal.

If the cursor is horizontally offscreen, a vertical browsing gesture can unexpectedly reposition the horizontal viewport. It also re-arms pending reveal after manual browsing cancelled it.

**Required fix:** Distinguish scrolling-generated navigation from direct keyboard input at the input-intent owner. Verify that residual arrow writes preserve the user's horizontal pan.

## P2 — Verification and scope

### 5. Deterministic tests still leave important regression paths unexercised

**Locations**
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift:145–163,200–210,229–233,280–325`
- `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift:137–165`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:20–52`
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ScrollPhysics.swift:89–95`

| Acceptance case | Remaining gap |
|---|---|
| Zero rebound | The gesture test uses a detached view. `window != nil` independently prevents inertia, so a regression in inertia suppression could pass. |
| Recognizer termination | Only pinch-ending-first is exercised. Reverse termination order and aggregate activity transitions remain unverified. |
| Outer paging | Assertions exercise geometry and controller projections without mounting the production `TabView(.page)`. |
| Cmd− | The test uses an exclusive observer and samples resize calls without awaiting configuration completion. |
| Post-presentation reveal | No explicit cursor-moving output followed by a visibility assertion. |
| Paste delivery | No suspended-write, rejected-write, or alternate-screen single-line paste case. |
| Writable TUI drag | The assertion checks increased write count without verifying mouse press, drag and release payloads. |
| Alternate-screen residual | The test begins at zero pan. It does not demonstrate partial vertical consumption followed by residual forwarding. |

The new header action dispatch, narrow-width measurements, scaled hit testing, and repeated IME reveal tests are meaningful improvements.

### 6. Round 1 whitelist expansion remains undocumented

**Locations**
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift:49`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift:62`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:404`
- `App/iOS/Testing/MobileTerminalSessionControllerTests.swift:342`

These four existing test files remain outside the literal §三 C.1 whitelist. Their migrations appear justified, but I found no corresponding whitelist expansion in the supplied specification or task contract.

Record the coordinator's scope decision. The necessary protocol migrations should remain.

## Round 1 closure matrix

| R1 item | Result | Assessment |
|---|---|---|
| #1 Multitouch ownership | **Closed structurally** | Sticky pinch ownership suppresses subsequent pan deltas and inertia until both recognizers finish. Aggregate gesture activity has one emitter. |
| #2 Manual 5 pt floor | **Closed structurally** | All three normalization sites are present. `5/16` becomes `5/12`, with recomputed pan bounds. |
| #3 Alternate-screen residual | **Partial** | Residual routing is restored. Generated arrows can still override browsing. |
| #4 Input-path reveal | **Open** | Paste timing and alternate-screen coverage remain defective. |
| #5 Coherent reveal | **Partial** | Same-layout idempotence is fixed. Cross-layout geometry remains inconsistent. |
| #6 Selection handles | **Closed** | Scaled visual stem and knob geometry are separated from the minimum 44×44 pt touch frame. |
| #7 Compact header | **Closed** | Wrapped fallback, dedicated actions row, narrow-width checks and wide-iPad measurement are present. Main file is 420 lines. |
| #8 Canonical viewport state | **Closed for reported lifecycle** | Consolidated reconciliation and binding-reset delegation are present. |
| #9 Deterministic coverage | **Partial** | Several important counterexamples remain untested. |
| #10 Whitelist | **Open** | Coordinator scope resolution remains undocumented. |

## Verification

- Forbidden directory modifications: **None found**.
- Existing test summary: `.build/test-all/20261226-000359-22345/summary.txt`
- Recorded exit code: **0**
- Recorded overall verdict: **PARTIAL**, consistent with `--only standards,swift,ios`.

I did not rerun builds or simulator tests during this read-only review.

**Approval condition:** Resolve the four functional findings and close the verification gaps. Because cursor visibility and input ownership have survived two review rounds, the repository's review discipline calls for revisiting their ownership model before another implementation pass.