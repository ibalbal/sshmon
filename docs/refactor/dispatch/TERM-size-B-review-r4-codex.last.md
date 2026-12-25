VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 1 | P2: 0

## Round 3 re-verification

| Finding | Result | Assessment |
|---|---|---|
| P1 #1 — Shared observer reconnect | **PASS** | `LiveConnectionTarget` requires matching online connection epochs. Both reconnect variants have regression coverage. |
| P1 #2 — Forced promotion surviving demotion | **PARTIAL** | Queued obligations are correctly pruned. An already admitted forced resize can still survive demotion before wire submission. |
| P2 #1 — FakePTYHandle identity | **PASS** | Active-state and arbitration-epoch revalidation are present, with ABA and awaiting-replacement tests. |
| P2 #2 — GPU pixel-box assertions | **PASS** | Four-scale, actively panned Metal assertions use independently calculated bounds with ≤1 px tolerance. |
| P2 #3 — Swift file limits | **PASS** | All 116 non-upstream modified/new Swift files satisfy the 500-line ceiling. |

## Remaining P1

### Forced controller synchronization loses its ownership requirement after admission

**Locations** under `Packages/SSHMonKit/Sources/SSHMonCore/`

- `Terminal/TerminalSessionTransportWriter.swift:163–185,245–264,407–412`
- `Terminal/TerminalSessionInputGate.swift:32–41,308–315`
- `Terminal/TerminalSessionAdmissionTypes.swift:107–117`
- `Connection/AirTTYTerminalAttachment+Input.swift:138–159`
- `Connection/AirTTYPTYActivity.swift:353–355,459–477`

The new obligation correctly owns queued forced synchronization. However, `nextResize()` converts it into an ordinary writable resize admission. The obligation ID participates in completion bookkeeping but does not constrain the transport token.

**Concrete counterexample**

1. A shared observer has already submitted its local layout revision.
2. Promotion to controller creates a forced synchronization.
3. The writer dequeues the request. Pause execution at `onBeforeWireWrite`.
4. The attachment becomes a shared observer again, remaining writable. Both `permissionEpoch` and `permissionRevocationSeq` remain unchanged.
5. Core processes the demotion and prunes `controllerObligation`.
6. Release the paused write. `canSendResize()` accepts the ordinary resize token because its generation, replay leg, writability and permission identity remain valid.
7. The stale forced resize reaches the host and can overwrite the new controller’s dimensions.

The added regression at `TerminalAuthoritativeSizeTests.swift:291–302` covers demotion **before dequeue**, leaving this in-flight case uncovered.

**Structural fix**

Preserve submission provenance through final wire admission. Controller-derived synchronization should carry its originating controller arbitration identity and require that identity to remain current through wire submission. Explicit live shared-writer resizes should retain their existing writable semantics.

Use the existing Connection-minted arbitration epoch. Add a deterministic `onBeforeWireWrite` regression demonstrating zero resize bytes, unchanged attachment size and unchanged submitted revision after shared-mode demotion. Include controller → shared observer → controller ABA coverage.

## Boundary and integrity verification

| Check | Result |
|---|---|
| Protected TERM-size-A tracked changes | **0** — `git diff HEAD --exit-code` returned 0 |
| Protected TERM-size-A untracked files, including ignored inventory | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files exceeding 500 lines | **0** |
| Upstream `Terminal.swift` | 7,519 lines, exclusively the two required DECCOLM guards |
| Files modified during review | **0** — initial and final Git status fingerprints match |

This was a read-only source and regression-test inspection. I did not execute builds, tests or Metal captures.

**Final disposition:** Four Round 3 findings are closed. P1 #2 remains open at the in-flight transport boundary.