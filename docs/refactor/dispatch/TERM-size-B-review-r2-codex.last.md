VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 4 | P2: 5

## Round 1 verification

### P1

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Unconfirmed claims no longer mutate reconnect size. Both reconnect scenarios have real-socket coverage. |
| 2 | PASS | Every accepted overflow reset invalidates `currentOutputSize` and retires pending boundaries through the cursor. |
| 3 | PARTIAL | Ordinary rejected resizes no longer spin. Failed forced promotion synchronization can still be lost. |
| 4 | PASS | Wheel, drag and release paths recheck current mouse-reporting authorization. |
| 5 | PARTIAL | Horizontal classification is corrected, but deferred classification introduces accumulator carryover. |
| 6 | PASS | Incremental pan accumulation uses live requested offsets. Vertical residual arithmetic has the correct sign. |
| 7 | PARTIAL | Padding subtraction is corrected. Pixel coordinates can still exceed the final valid pixel index. |

### P2

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Initial handshake control carries arbitration epoch `1`. |
| 2 | PASS | Remote appearance changes dirty checkpoints only for grid or scrollback changes. |
| 3 | PASS | Local pan completion settles interactive rendering independently of consumed movement. |
| 4 | PASS | The competing `sizeChanged` mutation is removed. Display synchronization uses the common projection helper. |
| 5 | PARTIAL | External callbacks execute outside the fake lock and epoch-zero admission is removed. Final identity validation remains incomplete. |
| 6 | PARTIAL | Coverage is substantially improved, but configuration ordering, cross-scale rendering and banner-action verification remain incomplete. |
| 7 | PARTIAL | Both new authoritative-size test files satisfy the limit. Several modified test files still exceed 500 lines. |

## P0

None identified.

## P1

### 1. Shared observers can automatically submit outstanding layout revisions on reconnect

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:35–60, 117–130, 253–259`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:35–41, 193–208`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift:87–90`

`armIfUnsubmittedAndEligible` requires writable admission but does not distinguish controller confirmation from shared-observer admission.

**Counterexample**

1. A session goes offline at `80×24`.
2. Local layout changes to `120×40`, leaving an outstanding revision.
3. The replacement attachment establishes an observer role with `writeMode == "shared"`.
4. Both admission cursors become writable.
5. Admission reevaluation automatically arms and submits `120×40`.

The observer silently changes the host grid on reconnect. This contradicts the frozen specification’s explicit shared-observer exemption.

**Structural fix**

Separate explicit local resize intent from automatic reconciliation. Carry confirmed role in the resize admission snapshot and require controller confirmation for automatic reconciliation. Preserve intentional live shared-writer resizing.

Add a reconnect test with an outstanding offline revision and shared-observer confirmation.

### 2. Failed forced promotion synchronization loses its outstanding obligation

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:91–129, 189–213, 331–333`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:61–70`

`forceSync` exists only in the pending slot. Taking the request clears that slot. After failure, automatic rearming requires unequal layout revisions.

**Counterexample**

1. A controller successfully submits `120×40`.
2. It is demoted. Another controller changes the host grid to `160×48`.
3. The original attachment is automatically promoted without changing its local layout.
4. Its forced `120×40` synchronization fails because Connection has advanced the replay leg.
5. Core subsequently observes the new leg.

The local revision already equals the last submitted revision. `armIfUnsubmittedAndEligible` therefore refuses to rearm. The promoted controller remains at the wrong host size.

The new rejection test covers an unsubmitted revision, which misses this case.

**Structural fix**

Represent a promotion synchronization obligation independently of layout revision equality. Retain it across failed attempts while suppressing repeated attempts against the same admission stamp. Retire it on successful submission or invalidation of its controller ownership.

### 3. Deferred gesture classification carries fractional remote wheel input across gestures

**Locations**

- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:29–33, 50–60, 76–83`
- `Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift:8–15`

A zero-delta `.began` now returns before `scrollAccumulator.consume` receives `began: true`. The first meaningful `.changed` subsequently consumes the previous gesture’s remainder.

**Counterexample**

With a `16 pt` row height:

1. Gesture A contributes `12 pt`, leaving `0.75` rows.
2. Gesture A ends.
3. Gesture B begins with zero delta.
4. Gesture B contributes `4 pt` in `.changed`.

The accumulator emits a remote wheel event even though gesture B moved only one quarter of a row.

**Structural fix**

Reset the accumulator at the beginning of a new gesture, independently of directional classification. Keep ownership unresolved until meaningful movement arrives.

### 4. Demo sessions can overwrite their actual initial layout with `80×24`

**Locations**

- `App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift:49, 138–142`
- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:133–143, 247–258`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift:104–126`

The demo transport initializes its authoritative size to a hard-coded `80×24`, while Core initializes its grid and local layout from `currentPTYSize`.

**Counterexample**

Open a demo preview in an already laid-out `120×40` terminal. Core starts with `120×40`, then accepts the demo transport’s `80×24` announcement. The local layout remains `120×40`, so an unchanged layout submission does not advance the revision and correct the grid.

The preview can remain incorrectly sized until a subsequent window resize.

**Structural fix**

Initialize the demo transport and Core from the same resolved initial layout. Apply this to both remote and local preview construction.

## P2

### 1. SGR-Pixel upper bounds remain inclusive

**Locations**

- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:292–300`
- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:370–379`

Both implementations clamp to the full grid extent and then round.

**Counterexample**

An 80-column grid with `8 pt` cells at `2×` has 1,280 physical pixels. A point at `639.9 pt` produces pixel `1280`, although the zero-based final pixel is `1279`.

**Structural fix**

Centralize coordinate conversion. Convert to physical pixel indices using floor and clamp to the half-open grid extent. Exercise the last pixel, trailing padding and bottom edge in both snapshot and fallback tests.

### 2. Configuration interleaving remains scheduler-dependent

**Location**

`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:155–177`

The first configuration now has a deterministic admission barrier. The second configuration still relies on `await Task.yield()` before resuming the parser.

**Counterexample**

The original MainActor task resumes before `t2` has submitted its configuration. The parser processes `cfg1` and returns `.applied`, violating the expected `.superseded` assertion.

Additionally, a thrown timeout while the parser queue is suspended skips `resume()`.

**Structural fix**

Wait for the second configuration’s actual admission revision before resuming the parser. Use a scoped suspension helper that guarantees queue resumption on every exit.

### 3. Fake PTY admission still accepts stale internal identity

**Locations**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–238, 360–377`

The original lock inversion is resolved. However, `claimControl` returns the external validation result without rechecking internal identity. Resize rechecks the replay leg but omits generation and current write permission.

**Counterexample**

A currentness closure causes the fake to advance arbitration or demote the attachment, then returns `true`. The claim can succeed against the captured old identity. The resize path can similarly append a resize after same-leg demotion.

**Structural fix**

Capture the relevant internal identity under lock, evaluate external authorization off-lock, then reacquire the lock and compare the complete admission identity before accepting or recording the operation.

### 4. Rendering and takeover tests still do not establish the claimed acceptance behavior

**Locations**

- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:194–295`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:260–275`
- `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:181–183`

The rendering test checks geometry at four backing scales, but GPU capture runs only at `2×`. Its positive pixel assertion counts red Kitty pixels. It does not establish DEC glyph rendering, DECDHL placement, Sixel rendering or the required one-pixel accuracy across scales.

The banner test constructs the banner, checks `primaryState`, and directly calls `session.requestControl()`.

**Counterexamples**

- Removing the banner button action leaves the takeover test green.
- Breaking DECDHL rendering while preserving Kitty rendering leaves the GPU assertions green.
- Breaking GPU translation specifically at `1.5×` leaves the capture assertions green.

**Structural fix**

Exercise the actual banner action through a UI interaction or a shared action implementation used by the button. Capture independent DEC and image fixtures at every required scale, asserting expected pixel locations and clipping tolerance.

### 5. Modified test files still exceed the hard file limit

**Locations**

| File | Current lines |
|---|---:|
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift:501–536` | 536 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift:501–527` | 527 |

These are concrete regressions against the 500-line rule. Their HEAD lengths were 486, 500 and 508 lines respectively.

**Structural fix**

Extract cohesive fixture or scenario groups from the affected files. Coordinate any additional file ownership required by the frozen whitelist.

## Scope and verification

- **TERM-size-A protected files modified: 0.** The protected-path `git diff HEAD --exit-code` returned `0`, and the untracked-file inventory contained no protected additions.
- Reviewed the uncommitted diff and inspected all eight requested new TERM-size-B files.
- The two new authoritative-size test files satisfy the 500-line limit.
- No files were modified during this review.

**Verification limitation:** This was a strictly read-only static review. I did not execute builds, tests, Metal captures or acceptance gates. The counterexamples above are derived from source inspection.