VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 2 | P2: 3

## Round 2 re-verification

| Round 2 finding | Result | Assessment |
|---|---|---|
| P1 #1 Shared observer reconnect | **PARTIAL** | Replacement attachments are covered. Same-handle reconnects can still submit offline revisions. |
| P1 #2 Failed forced promotion sync | **PARTIAL** | Failed attempts retain their obligation, but demotion can leave a stale forced submission pending. |
| P1 #3 Fractional wheel remainder | **PASS** | Accumulator reset precedes zero-delta gesture deferral. |
| P1 #4 Demo initial dimensions | **PASS** | Both production demo entry points supply the actual initial layout. |
| P2 #1 SGR-Pixel bounds | **PASS** | Both coordinate paths use the centralized exclusive-bound calculation. |
| P2 #2 Configuration interleaving | **PASS** | Explicit revision barriers and deferred parser-queue resumption are present. |
| P2 #3 FakePTYHandle identity | **PARTIAL** | Claim revalidation improved. Resize still accepts an incomplete identity. |
| P2 #4 GPU and takeover evidence | **PARTIAL** | Four-scale captures and shared takeover action exist. GPU assertions remain insufficiently discriminating. |
| P2 #5 Swift file limits | **FAIL** | Nine modified Swift files exceed 500 lines. |

## P0

None identified.

## P1

### 1. Same-handle reconnect can submit a shared observer’s offline resize

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:44–49`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:39–63,129–131,277–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:311–338`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:187–217`

`LocalResizeTarget` requires matching attachment and permission epochs and delivered writability. It does not require an online attachment when recording an explicit layout intent.

The reconnect cursor preserves writability. The newly added controller-only reconciliation guard does not govern an already pending explicit intent.

**Counterexample**

1. A shared observer is online and writable.
2. `.reconnecting` makes the existing handle offline.
3. The user resizes to `120×40`.
4. `notifyLocalLayoutChanged()` creates a pending target. Admission temporarily fails because the connection is offline.
5. `.reconnected` restores the same handle, attachment epoch and permission epoch.
6. The pending resize becomes admissible and sends `120×40` without a new live gesture.

The new regression test replaces the attachment. That changes the attachment epoch and misses this path.

**Structural fix**

Separate recording local capacity from creating a live shared-writer submission. Bind explicit shared-writer intents to an online connection identity when created. Let confirmed controllers exclusively reconcile offline revisions. Add a same-handle reconnect regression test.

### 2. Forced promotion submission survives demotion to shared observer

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:66–69,94–103,119–130,293–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:32–41`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:56–70`

The writer stores promotion intent twice, in `pendingControllerObligation` and `PendingLocalSync.forceSync`. Pruning clears the former while leaving the latter intact.

A controller-to-shared-observer transition preserves `canWrite`, so it also preserves `permissionEpoch`.

**Counterexample**

1. A shared observer has already submitted its current layout revision.
2. During replay, it becomes controller. The writer creates a forced pending synchronization.
3. Before replay ends, it becomes a shared observer again.
4. `pruneStaleControllerObligation` clears the controller obligation.
5. The pending target still matches, and `current.forceSync` remains true.
6. Replay ends. The shared observer submits the stale promotion resize despite having no new local layout revision.

**Structural fix**

Make the controller obligation the sole owner of forced synchronization. Remove the duplicated forced bit from the pending slot. Derive forced eligibility from a currently valid controller obligation, and retire that obligation on loss of controller ownership. Add a replay-blocked promotion/demotion regression test with an unchanged submitted revision.

## P2

### 1. FakePTYHandle resize still lacks complete identity revalidation

**Location**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:366–385`

The resize snapshot omits `currentArbitrationEpoch`. Both checks also accept `.awaitingReplacement` through `inputState != .ended`.

**Counterexample**

During `token.isCurrent()`, emit a controller-to-shared-observer transition followed by promotion back to controller. The arbitration epoch advances while generation, replay leg and final writability remain unchanged. Returning `true` allows the fake to record the stale resize.

Likewise, `interruptTransport(.daemonUnavailable)` can move a hosted handle into `.awaitingReplacement` without satisfying either rejection condition.

**Structural fix**

Capture and compare the complete resize admission identity under lock, require active ownership, and keep external validation off-lock. Include arbitration-epoch and replacement-state transitions in the regression tests.

### 2. GPU tests establish visibility without establishing precise placement

**Location**

`Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:247–277,306–323`

The new captures cover all four backing scales and independently render DEC and image fixtures. The takeover action is also correctly shared at `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:182,225`.

However, the GPU assertions count matching pixels somewhere inside the expected band. They do not bound the actual rendered extent to the claimed one-pixel tolerance.

**Counterexample**

A renderer shifts a glyph or image vertically by several pixels while preserving partial overlap with the expected band. The minimum pixel-count assertions still pass. Rendering ordinary single-width glyphs in place of DECDWL can also satisfy the current visibility checks.

**Structural fix**

Use distinguishable fixtures with independently calculated expected geometry. Assert actual channel or glyph bounds, reject pixels outside the permitted bands, and verify double-width and double-height geometry explicitly.

### 3. Nine modified Swift files exceed the hard limit

The complete tracked-diff inventory produced the following counts.

| File | Lines |
|---|---:|
| `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:501–7519` | 7,519 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift:501` | 501 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift:501–503` | 503 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift:501–524` | 524 |

The three files specifically identified in Round 2 have been brought under the limit. The full touched-file inventory still fails the stated rule.

**Structural fix**

Extract cohesive test scenarios and fixtures into sibling files. Resolve the existing oversized `Terminal.swift` through an approved source decomposition or an explicit governing-spec exception. The supplied review criteria contain no grandfathering exception.

## Scope and verification

| Check | Result |
|---|---|
| TERM-size-A protected tracked modifications | **PASS — 0** |
| TERM-size-A protected untracked additions | **PASS — 0** |
| All eight requested new B files inspected | **PASS** |
| Every modified/new Swift file ≤ 500 lines | **FAIL — 9 violations** |
| Files modified during review | **0** |

The protected-path `git diff HEAD --exit-code` returned `0`. The untracked inventory contained no protected additions. The initial and final `git status --short` checksums matched.

**Verification limitation:** This was a read-only static review. I did not execute builds, tests, Metal captures, unwired-hook checks or acceptance gates. The counterexamples are derived from source inspection.