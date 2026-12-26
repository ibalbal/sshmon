VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 0 | P2: 1

## Round 4 P1 re-verification

**PASS.** Controller ownership now survives admission through final wire submission.

- `TerminalSessionTransportWriter.swift:172–205` binds controller resizes to their arbitration epoch.
- `TerminalSessionAdmissionTypes.swift:109–115` rejects stale controller admissions.
- `AirTTYTerminalAttachment+Input.swift:138–150` and `AirTTYPTYActivity.swift:459–477` revalidate ownership after `onBeforeWireWrite`.
- Both fake transports enforce the controller epoch.
- The 6A and 6B regressions cover shared-mode demotion and ABA invalidation.

## Remaining P2

**Promotion can schedule duplicate resize submissions.**

`TerminalSessionEventHandler.swift:145,213` advances parsed admission before processing the promotion. This can wake the resize consumer through `TerminalSessionInputGate.swift:244–253` and `TerminalSessionTransportWriter.swift:354–362`.

A possible ordering is:

1. The consumer admits an unsubmitted controller layout before the forced obligation exists.
2. `TerminalSessionEventHandler+Size.swift:65` creates the forced obligation.
3. The first submission succeeds with `obligationID == nil`, leaving the new obligation outstanding.
4. The consumer submits the same layout again.

The host's idempotent size commit limits the impact. However, the single-submission guarantee is not structurally enforced, and the new ABA test's hook-count assertion can become scheduling-dependent.

The writer should recognize a successful in-flight submission satisfying the same controller identity and layout obligation.

## Repository checks

| Check | Result |
|---|---|
| Protected TERM-size-A files modified | **0** |
| Modified/new Swift files | 117 |
| Non-upstream Swift files ≤ 500 lines | **116/116** |
| Non-upstream maximum | 500 lines |
| Excluded upstream `Terminal.swift` | 7,519 lines |
| Files modified during review | **0** |

Initial and final Git status fingerprints matched. This was read-only source and regression-test inspection. No builds or tests were executed.

**Final disposition:** The Round 4 P1 is closed. One P2 remains concerning duplicate promotion synchronization.