# Round 5 — Adversarial code review

## 1. Verdict

**REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 2**

The production fixes address the principal Round 4 authentication, localization and confirmation defects. However, two deterministic application-test failures remain, including an unconditional recursive call that would crash the UI test process.

I inspected all **39 tracked file diffs** against `5f6962a83684b5291e85c2640d673dd02b9669a1`, all five specified untracked Swift files, the applicable contracts, and relevant unchanged dependencies. The unrelated `AGENTS.md` change is excluded from the card assessment.

**Read-only constraints observed.** No files were modified, builds or tests executed, GUI interactions performed, or live daemon, launchd, SMAppService or user-data operations attempted.

---

## 2. Round 4 finding closure table

| R4 finding | Status | Evidence and assessment |
|---|---|---|
| **P1-1 — IPC error provenance** | **CLOSED in production** | `InProcessMeshIPCClient.swift:232–271` distinguishes thrown bridge failures, invalid envelopes, malformed successful responses and status-less envelopes from actual HTTP errors. `MeshIPCClient.swift:12–18,41–54,227–243` preserves channel provenance and normalizes negotiation decoding failures. `MeshDaemonController+Authentication.swift:110–130,231–246` consumes these classifications correctly. Direct application-level coverage has a remaining weakness described in P2-1. |
| **P1-2 — Semantic diagnostic localization** | **CLOSED for reported scenarios** | `NetdNotice.swift:18–99,185–242` preserves typed exit codes, startup failures, IPC decoding failures and separate log snippets. `MeshDaemonController+NetdLifecycle.swift:240–266,332–337,385–389` propagates semantic causes. `MeshDaemonController+DaemonReadiness.swift:46–57` localizes startup errors. `NetdNoticeVisibilityUITests.swift:355–408` exercises the specified retained values. Residual duplicate diagnostic storage is covered by P2-2. |
| **P2-1 — MAS fixture routing** | **CLOSED** | `NetdNoticeAuthLifecycleTests.swift:116–158,159–196` decodes request envelopes, uses `inProcessClient:`, covers all six scenarios and checks exactly one status and login request before recovery. This selects the production mode at `MeshDaemonController.swift:222–225`. |
| **P2-2 — Narrow geometry and synchronization** | **OPEN — escalated to P1** | `NetdNoticeVisibilityUITests.swift:261–304` correctly strengthens widths, wrapping, finite dimensions and positive button heights. However, the new synchronization helper at `:449–469` recursively invokes itself before inspecting any snapshot. The geometry assertions cannot complete. |
| **P2-3 — Confirmation ownership and semantics** | **CLOSED** | `NetdNotice.swift:250–309,319–350` removes the obsolete associated confirmation string and derives affirmative wording and destructive semantics from the captured identity. `NetdNoticeCallout.swift:35–48` uses the target’s properties. `NetdNoticeRestartAndFeedbackTests.swift:129–142` verifies the stopped-job behavior. |

**Closure totals — four reported defects closed in production, one open.**

### LaunchAgent recovery and restart safety

The previously established protections remain intact by source inspection.

| Invariant | Result | Evidence |
|---|---|---|
| Positive managed process identity | PASS | `DaemonLaunchAgentController.swift:83–153` |
| Changed or unverified identity refuses destruction | PASS | `MeshDaemonController+NetdNotices.swift:64–90,130–153` |
| Stopped job receives non-destructive start | PASS | `MeshDaemonController+NetdNotices.swift:145–160` |
| Exit-113 recovery remains bounded | PASS | `DaemonLaunchAgentController.swift:323–387` |
| Protective probe and final retry omit `-k` | PASS | `DaemonLaunchAgentController.swift:352,382` |
| Approval and cancellation revalidation | PASS | `DaemonLaunchAgentController.swift:297–317,330–385` |
| Child handoff reruns ownership selection | PASS | `MeshDaemonController+NetdNotices.swift:172–187` |
| Socket baseline precedes asynchronous probe | PASS | `MeshDaemonController+NetdLifecycle.swift:314–328,347–374` |
| Responsive session-set comparison remains atomic | PASS | `mesh/netd/daemon_restart.go:132–145` |

I found no new P0 counterexample within the approved F.1–F.3 architecture. The external launchd identity observation and subsequent label-based kickstart remain separate operations, as acknowledged in Round 4.

---

## 3. New and remaining findings

### P1-1 — Accessibility synchronization helper recurses unconditionally

**Locations**

- `App/Tests/SSHMonAppTests/NetdNoticeVisibilityUITests.swift:281–288`
- `App/Tests/SSHMonAppTests/NetdNoticeVisibilityUITests.swift:409–413`
- `App/Tests/SSHMonAppTests/NetdNoticeVisibilityUITests.swift:449–469`

The newly introduced helper contains this implementation inside its retry loop.

```swift
let snapshot = try collectSynchronizedSnapshot(from: hosting) { snap in
    snap.buttons.contains(where: { $0.title == "Restart Now…" })
        && snap.buttons.contains(where: { $0.title == "Open Login Items" })
        && snap.buttons.contains(where: { $0.title == "Close" })
}
```

This invokes the same helper again, with no terminating condition before the recursive call.

Consequently:

1. The first iteration refreshes layout and flushes Core Animation.
2. It recursively enters another eight-iteration loop.
3. No invocation reaches its predicate evaluation.
4. The RunLoop commit and final snapshot collection are unreachable.
5. The application test process eventually exhausts its stack.

Affected tests:

- `testWorkbenchSurfacesNoticesLifecycleActionFailuresNarrow420ptWrappingAndZeroHealthyHeight`
- `testLiveLanguageSwitchToEnglishTranslatesNoticesTransportFeedbackAndConfirmations`

The embedded English-button predicate is also inappropriate for the Chinese narrow-layout scenario.

**Required correction**

The synchronization helper should collect one raw snapshot per attempt.

```swift
let snapshot = NetdAccessibilitySnapshot.collect(from: hosting)
if predicate(snapshot) { return snapshot }
```

Keep scenario-specific predicates exclusively at the callers. Retain the bounded retry, layout flush and final diagnostic assertion.

This is a deterministic test-host failure. Both successful build-for-testing results are compatible with this defect.

### P1-2 — Coalesced ensure regression deterministically fails on MAS

**Locations**

- `App/Tests/SSHMonAppTests/NetdNoticeAuthLifecycleTests.swift:72–108,441–452`
- `App/macOS/Mesh/MeshDaemonController.swift:218–233`
- `App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:37–49,113–122`
- `SSHMon.xcodeproj/project.pbxproj:910–913`

The coalescing test is compiled on both tracks and injects `ControlledAuthIPCClient` through `ipcClient:`.

That initializer sets `usesInProcessEngine = false`. Consequently, the MAS build enters the following branch.

```swift
#if SSHMON_MAS
runMode = .attachOnly
return await attachToRunningDaemon(
    unavailableContent: .daemonFailure(.external("连接服务不可用"))
)
```

The status gate returns `MeshIPCError.daemonUnavailable`, but `attachToRunningDaemon` prioritizes the supplied override at line 121.

| Track | Actual feedback content |
|---|---|
| Direct | `.daemonFailure(.ipcError(.daemonUnavailable))` |
| MAS | `.daemonFailure(.external("连接服务不可用"))` |
| Test expectation on both tracks | `.daemonFailure(.ipcError(.daemonUnavailable))` |

The assertion at `NetdNoticeAuthLifecycleTests.swift:107` necessarily fails on MAS.

This is independent of the corrected six-scenario in-process fixture.

**Required correction**

Preserve the underlying semantic failure at the lifecycle owner across both attach paths. If MAS intentionally requires a distinct generic presentation, represent that policy semantically and test it explicitly.

Keep the assertion that a non-silent login joining a silent ensure receives meaningful feedback. Avoid weakening the test to a generic non-nil check.

### P2-1 — Direct application fixture does not exercise the claimed policy-denial classification

**Locations**

- `NetdNoticeAuthLifecycleTests.swift:199–221`
- `AirTTYConnectionErrors.swift:216–230`
- `AirTTYControlNegotiator.swift:91–97,276–286`
- `MeshCoreTests+DaemonIPC.swift:16–47`

The Direct 401 fixture supplies:

```json
{"code":"policyDenied","message":"invalid control key"}
```

`AirTTYConnError.init(from:)` requires `retryable`. Its absence causes decoding to fail. The negotiator converts that failure into an internal channel protocol error before reaching `mapHelloFailure`.

The application test still passes its `.daemonError` assertion because the alternative error also belongs to the channel.

Additionally, both Direct scenarios fail during the initial status ensure, before `loginWithTOTP` executes. They cannot independently establish login-stage classification.

The package test correctly encodes a complete `AirTTYConnError`, and its recorded execution passed. That establishes useful adapter-level coverage.

**Required correction**

Generate the application fixture from the actual Codable error type, derive HTTP content length from its bytes, and verify the intended diagnostic. Add a successful ensure followed by a login-stage negotiation failure if end-to-end login-stage coverage is claimed.

### P2-2 — LaunchAgent retains a second, pre-resolved error representation

**Locations**

- `DaemonLaunchAgentController.swift:226,267,276–279,308–316,327,343,398`
- `MacDaemonLifecycleTests+LaunchAgentRegister.swift:391–394`
- `MacDaemonLifecycleTests.swift:64,81–83`

Production lifecycle presentation now correctly consumes `NetdDiagnosticDetail`. However, `DaemonLaunchAgentController` continues to maintain:

```swift
private(set) var lastError: String?
```

Failure resolution stores `error.localizedDescription` and separately constructs the semantic diagnostic returned to the controller.

The Boolean `start()` and `restart()` wrappers also remain alongside the detailed results. The inspected production callers use the detailed variants.

This leaves a redundant representation that can retain the previous display language. I found no remaining production notice renderer consuming that string, so this is a maintainability finding without a demonstrated current UI regression.

**Required correction**

Complete the migration to typed results. Remove redundant Boolean wrappers and string storage where unnecessary, migrate remaining tests, and derive any genuinely required diagnostic text lazily from semantic state.

This follows `AGY-CODE-RULES.md:11–13,20,26`.

---

## 4. Apple HIG five-lens re-audit

**Overall rating — Good, subject to runtime verification.**

**Source-level findings: Critical = 0 | High = 0.**

The shared notice strip supports AirTTY’s terminal-first design. Recovery information is available near the affected interaction, and healthy workspaces avoid persistent warning chrome.

| Lens | Critical | High | Assessment |
|---|---:|---:|---|
| Accessibility | 0 | 0 | Severity is communicated through text and symbols. Decorative icons are hidden from accessibility. Notice text uses 11.5 pt, and compact buttons declare 26 pt height. |
| Platform conventions | 0 | 0 | Native confirmation dialog, explicit Cancel, conditional destructive role, top-of-stage placement and aligned account-sheet widths. |
| Visual design and craft | 0 | 0 | Restrained semantic tints, multiline notice content, compact actions and zero-spacing Workbench integration. |
| Interaction and feedback | 0 | 0 | Status-less bridge failures preserve OTP input. Registration retry, Login Items and confirmed restart invoke their owners. Stopped-job confirmation uses non-destructive semantics. |
| Content and writing | 0 | 0 | The reported startup, readiness, fallback and confirmation messages resolve through localized templates. External child log snippets remain independently appended. |

### Source evidence

- `NetdNoticeCallout.swift:27–48,110–143,179–208,225–253`
- `SettingsNeutralButtonStyle.swift:9–26`
- `WorkbenchRootView+Stage.swift:29–35`
- `WorkbenchRootView+Sheets.swift:27–45`
- `SidebarAccountModalSheet.swift:14–34,64–78`
- `MeshTwoFactorModalSheet.swift:46–62,109–113`
- `NetdNotice.swift:56–99,199–234,274–308`

### Local HIG references

| Reference | Guidance |
|---|---|
| `accessibility.md › Vision` | “Convey information with more than color alone.” |
| `accessibility.md › Mobility` | Desktop minimum control size of 20 × 20 pt. |
| `layout.md › Adaptability` | “Design a layout that adapts gracefully and consistently.” |
| `buttons.md › Content` | “Ensure that each button clearly communicates its purpose.” |
| `alerts.md › Buttons` | “If there’s a destructive action, include a Cancel button.” |
| `feedback.md › Best practices` | “Show people when a command can’t be carried out and help them understand why.” |
| `writing.md › Best practices` | “Write clear error messages.” |

The source-level design gate meets the requested severity threshold. Rendered contrast, actual accessibility frames, VoiceOver traversal, keyboard focus and enlarged-text behavior remain unverified. P1-1 currently prevents the proposed narrow-layout and language-switch tests from completing.

---

## 5. Hygiene table

| Check | Result | Evidence |
|---|---|---|
| Entire tracked diff | PASS | 39 files inspected |
| Five untracked Swift files | PASS | All five inspected in full |
| Production Swift ≤500 lines | PASS | Largest changed file `AppModel+PanelsAndAppearance.swift`, 471 lines |
| Mesh controller ≤500 lines | PASS | `MeshDaemonController.swift`, 468 lines |
| macOS SwiftUI views ≤350 lines | PASS | Largest changed view `MeshNetworkView.swift`, 338 lines |
| Tests ≤500 lines | PASS | Largest changed test `NetdNoticeVisibilityUITests.swift`, 486 lines |
| Modified lock discipline | PASS | `AirTTYNetdLifecycleTestSupport.swift:143–199`, `NetdNoticeTestSupport.swift:130–154,221–223,245–252,307–343`. Injected callbacks and continuation notifications execute outside modified lock bodies. |
| Single mock operation history | PASS | `AirTTYNetdLifecycleTestSupport.swift:32,72–101,143–199` |
| Single notice presentation owner | PASS | All four surfaces use `NetdNoticeCallout` |
| Independent operation/lifecycle feedback | PASS | `MeshDaemonController.swift:61–67`, `MeshDaemonController+NetdNotices.swift:17–37` |
| Single confirmation semantics owner | PASS | `NetdNotice.swift:250–309` |
| Single diagnostic representation | **PARTIAL** | P2-2 |
| Legacy combined Mesh banner API removal | PASS | Independent symbol search |
| Positive restart identity | PASS | Managed and owned-child confirmation validation |
| Atomic responsive restart | PASS | `mesh/netd/daemon_restart.go:132–145` |
| Bounded exit-113 recovery | PASS | `DaemonLaunchAgentController.swift:323–387` |
| Non-destructive recovery retries | PASS | `DaemonLaunchAgentController.swift:352,382` |
| Approval revalidation | PASS | Success, failure, probe and final-retry branches |
| MAS production adapter provenance | PASS by inspection | `InProcessMeshIPCClient.swift:232–299` |
| Direct adapter provenance | PASS | Source inspection and recorded package test |
| MAS application-test correctness | **FAIL** | P1-2 |
| Direct application fixture fidelity | **PARTIAL** | P2-1 |
| Zero fake buttons | PASS | Source inspection and recorded unwired-hooks gate |
| Zero added test `sleep` / `Task.yield()` | PASS | Tracked additions and five untracked files |
| Literal zero across changed test files | QUALIFIED | Existing `Task.sleep` remains at `TerminalPerformanceBaselineBench+Pipeline.swift:142` |
| Error-handling hygiene | QUALIFIED | Existing peer-refresh `try?` remains at `MeshDaemonController.swift:352` and `MeshDaemonController+Authentication.swift:102`. Scratch teardown uses `try?` at `NetdNoticeAuthLifecycleTests.swift:443`. |
| Healthy Workbench zero footprint | PASS by inspection | Conditional body and zero-spacing parent |
| 420-point geometry verification | **FAIL** | P1-1 |
| Live-language rendered verification | **FAIL** | P1-1 |
| Catalog completeness | PASS | 2,643 macOS keys, zero missing English translations |
| Catalog diff hygiene | PASS | Independently verified +663 / −0, 39 added bilingual entries |
| MAS conditional compilation | PASS by inspection | Direct process and socket operations remain conditionally excluded |
| Data isolation | PASS by inspection | Scratch fixtures, injected IPC, mock LaunchAgent services |
| System network configuration | PASS | No mutation introduced |
| `git diff --check` | PASS | Independently verified against `5f6962a8` |
| Direct build-for-testing | REPORTED PASS | Coordinator-provided result |
| MAS build-for-testing | REPORTED PASS | Coordinator-provided result |
| macOS application tests | PENDING | Intentionally deferred |
| Full dual-track acceptance | PENDING | Neither complete track established |

### Five new Swift file sizes

| File | Lines |
|---|---:|
| `NetdNoticeTestSupport.swift` | 442 |
| `NetdNoticeAuthLifecycleTests.swift` | 454 |
| `NetdNoticeRestartAndFeedbackTests.swift` | 223 |
| `NetdNoticeRecoveryAndFeedbackTests.swift` | 267 |
| `NetdNoticeVisibilityUITests.swift` | 486 |

### Acceptance evidence

I independently inspected `.build/test-all/20261226-112858-67804/summary.txt` and the relevant recorded logs.

| Step | Recorded result |
|---|---|
| Apple standards | PASS |
| Data isolation | PASS |
| Unwired hooks | PASS — 151 scanned, 139 wired, 12 allowlisted |
| Go file-size check | PASS |
| SSHMonKit | 1,256 passed, 0 failed, 2 skipped |
| SwiftTerm | 312 passed, 0 failed, 7 skipped |
| Updated Direct hello package test | PASS — `logs/swift-sshmonkit.log:258–259` |
| Selected required tests | PASS |
| Source consistency | Consistent |
| macOS application tests | DESELECTED |
| Overall conclusion | **PARTIAL**, exit 0 |

The recorded evidence establishes package-level and standards compliance. The application-test defects identified above remain outside those executed suites.

---

## Final disposition

**REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 2**

Retain the production IPC provenance corrections, positive restart identity, bounded exit-113 recovery and captured confirmation semantics.

The immediate blockers are the recursive accessibility helper and the deterministic MAS coalescing assertion failure. Correct both before relying on application-test execution for acceptance.

Keep `BACKLOG.md:201,299` open pending successful dual-track acceptance. The separate duplicate-bundle registration issue at `BACKLOG.md:300` remains appropriately documented.

No live verification was attempted during the user's `HandsOnSignedD` session.