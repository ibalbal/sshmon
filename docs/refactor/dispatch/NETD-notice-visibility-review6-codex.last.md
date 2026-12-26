# Round 6 — Adversarial code review

## 1. Verdict

**REQUEST_CHANGES — P0: 0 | P1: 0 | P2: 1**

Both deterministic Round 5 application-test blockers are resolved. The production lifecycle, restart identity, and IPC error-classification changes withstand this review.

One testing gap remains. The Direct application fixture exercises login-response decoding failures, but the login-stage control-negotiation failure explicitly requested in Round 5 remains uncovered.

I inspected all **39 tracked diffs**, all **five untracked Swift files**, the prior review records, and relevant unchanged dependencies against `5f6962a83684b5291e85c2640d673dd02b9669a1`.

**Strict read-only constraints observed.** No files were modified, builds or tests executed, GUI interactions performed, or live daemon, launchd, SMAppService, or AirTTY user-data operations attempted.

## 2. Round 5 closure table

| Finding | Status | Independent verification |
|---|---|---|
| **P1-1 — Recursive accessibility synchronization** | **CLOSED** | `NetdNoticeVisibilityUITests.swift:449–465` directly collects snapshots, evaluates the supplied predicate, performs at most eight retry iterations and makes a final assertion. No recursive invocation remains. |
| **P1-2 — MAS coalesced ensure assertion** | **CLOSED** | `NetdNotice.swift:23,74–75` introduces the semantic diagnostic. `MeshDaemonController+NetdLifecycle.swift:47–49,113–122` selects it on MAS. `NetdNoticeAuthLifecycleTests.swift:103–111` asserts the exact respective values on both tracks. |
| **P2-1 — Direct fixture fidelity and login-stage coverage** | **PARTIAL** | `NetdNoticeTestSupport.swift:59–110` provides valid hello JSON, byte-counted HTTP responses, complete request reads and send loops. `NetdNoticeAuthLifecycleTests.swift:206–272` fixes the policy-denial fixture and exercises actual login-response decoding versus HTTP rejection. The requested login-stage negotiation failure remains uncovered. |
| **P2-2 — Redundant diagnostic representation and Boolean wrappers** | **CLOSED** | `DaemonLaunchAgentController.swift:225–226,264–277,295–315,390–400` maintains typed `lastFailure` exclusively. Boolean wrappers are gone. Both existing test files use the detailed API. |

### Accessibility synchronization verification

| Caller | Result | Evidence |
|---|---|---|
| `testWorkbenchSurfacesNoticesLifecycleActionFailuresNarrow420ptWrappingAndZeroHealthyHeight` | PASS by inspection | `NetdNoticeVisibilityUITests.swift:281–304` supplies separate wide and narrow predicates using Chinese notice text and action titles. |
| `testLiveLanguageSwitchToEnglishTranslatesNoticesTransportFeedbackAndConfirmations` | PASS by inspection | `NetdNoticeVisibilityUITests.swift:409–423` supplies the English Restart Now, Open Login Items and Close predicates. |
| Shared synchronization helper | PASS | `:453–464` has bounded control flow and an explicit failure assertion for nonconvergence. |

Actual accessibility-tree convergence and rendered geometry remain pending GUI execution.

### R1–R4 invariant revalidation

| Invariant | Result | Source evidence |
|---|---|---|
| Positive managed process identity | PASS | `DaemonLaunchAgentController.swift:83–153` |
| Missing socket identities alone cannot authorize destruction | PASS | `MeshDaemonController+NetdNotices.swift:64–90,130–153` |
| Changed or indeterminate job identity refuses restart | PASS | `MeshDaemonController+NetdNotices.swift:89–90,130–138` |
| Stopped job receives non-destructive start | PASS | `MeshDaemonController+NetdNotices.swift:145–160` |
| Owned-child confirmation binds epoch and handle | PASS | `MeshDaemonController+NetdNotices.swift:95–100,162–187` |
| Responsive restart atomically compares confirmed sessions | PASS | `MeshDaemonController+NetdNotices.swift:228–243`, `mesh/netd/daemon_restart.go:132–145` |
| Exit-113 recovery is bounded per operation | PASS | `DaemonLaunchAgentController.swift:321–388` |
| Protective probe and final retry omit `-k` | PASS | `DaemonLaunchAgentController.swift:352,382` |
| Approval and cancellation revalidation | PASS | `DaemonLaunchAgentController.swift:295–315,329–385` |
| Child handoff reruns ownership selection | PASS | `MeshDaemonController+NetdNotices.swift:172–187` |
| Socket baseline precedes asynchronous probe | PASS | `MeshDaemonController+NetdLifecycle.swift:314–328,347–374` |
| Cached local-netd upgrade renegotiation | PASS | `MeshDaemonController+NetdLifecycle.swift:97–109` |
| Failed initial bootstrap remains retryable | PASS | `MeshDaemonController.swift:327–331,382–403` |
| Independent operation and lifecycle feedback | PASS | `MeshDaemonController.swift:61–67`, `MeshDaemonController+NetdNotices.swift:17–37` |
| Duplicate-bundle guidance and refusal lifetime | PASS for prior counterexamples | `MeshDaemonController+NetdLifecycle.swift:143–164`, `MeshDaemonController+NetdNotices.swift:195–221,228–243` |
| 2FA cancellation during suspended ensure | PASS | `MeshDaemonController+Authentication.swift:73–79,201–209` |
| Direct IPC provenance | PASS in production | `MeshIPCClient.swift:12–18,41–54,227–243` |
| MAS IPC provenance | PASS in production | `InProcessMeshIPCClient.swift:232–271` |
| Semantic localization and confirmation ownership | PASS | `NetdNotice.swift:59–104,204–246,255–314` |

I found no new P0 or P1 counterexample to these production invariants.

The previously acknowledged separation between observing launchd job identity and issuing a label-based kickstart remains an architectural limitation.

## 3. Remaining finding

### P2-1 — Direct login-stage control-protocol failure remains untested

**Locations**

- `App/Tests/SSHMonAppTests/NetdNoticeAuthLifecycleTests.swift:206–233,238–272`
- `App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift:73–109`
- `App/macOS/Mesh/MeshDaemonController+Authentication.swift:119–130,231–245`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYControlNegotiator.swift:231–260`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYConnectionHTTP.swift:305–307`

Round 5 specifically requested successful ensure followed by a login-stage negotiation failure when claiming end-to-end login-stage coverage.

The new Direct fixture establishes the following scenarios.

| Response | Failure stage | Error classification |
|---|---|---|
| Encoded policy-denied 401 | Initial `/hello` during ensure | `AirTTYConnError(.policyDenied, stage: .channel)` |
| Malformed 200 hello | Initial `/hello` during ensure | `MeshIPCError.decodingFailed` |
| Malformed 200 login body | Login response decoding | `MeshIPCError.decodingFailed` |
| Genuine 500 login rejection | Login API response | `MeshIPCError.apiError` |

Both login-stage responses explicitly carry valid `AirTTY-Instance` headers at lines 241–242.

Consequently, neither login-stage scenario reaches the channel-error classification responsible for protecting OTP input from control-protocol failures.

#### Concrete counterexample

Use the existing successful hello and status responses, followed by a successful HTTP login response whose `AirTTY-Instance` header is missing.

1. Ensure succeeds.
2. `loginWithTOTP` executes.
3. `AirTTYControlNegotiator.swift:248–250` throws `protocolError("Missing AirTTY-Instance")`.
4. `AirTTYConnectionHTTP.swift:305–307` constructs `AirTTYConnError(.internal, stage: .channel)`.
5. `MeshDaemonController+Authentication.swift:242–244` must recognize the channel stage and preserve the OTP.

The current production implementation handles this correctly. However, removing the `connError.stage == .channel` condition would leave the newly added Direct scenarios passing while reintroducing the original OTP regression.

The fixture also consumes responses by connection order at `NetdNoticeAuthLifecycleTests.swift:244–251`. Its queue-empty assertion establishes three connections. It does not independently validate the three HTTP methods and paths. The socket helper reads the headers solely to determine content length.

**Required correction**

Extend the existing Direct fixture with a login-stage protocol failure, preferably a missing instance header or a rejected renegotiation following HTTP 428. Assert the exact lifecycle diagnostic, empty `totpModalError`, and retained modal state.

Have the fixture validate the expected method/path sequence as it consumes requests. The existing package fixture at `MeshCoreTests+DaemonIPC.swift:413–422` provides a suitable pattern.

No production API change is required.

## 4. Apple HIG five-lens re-audit

**Overall rating — Good. Critical: 0 | High: 0**

The shared notice component keeps recovery information close to the affected interaction while preserving the terminal-first Workbench layout.

| Lens | Critical | High | Assessment |
|---|---:|---:|---|
| Accessibility | 0 | 0 | Text and symbols communicate severity. Decorative symbols are accessibility-hidden. Notice typography is 11.5 pt and compact buttons declare 26 pt height. |
| Platform conventions | 0 | 0 | Native confirmation dialogs, explicit Cancel, conditional destructive roles and consistent account-sheet widths. |
| Visual design and craft | 0 | 0 | Semantic tints, vertically wrapping messages and conditional zero-footprint Workbench integration. |
| Interaction and feedback | 0 | 0 | Lifecycle failures remain visible independently of operation banners. Recovery actions reach their respective owners. |
| Content and writing | 0 | 0 | Semantic startup, transport, fallback and restart diagnostics resolve through localized templates. Stopped-job confirmation accurately describes starting the service. |

**Source evidence**

- `NetdNoticeCallout.swift:27–48,110–143,179–208,225–253`
- `SettingsNeutralButtonStyle.swift:9–26`
- `WorkbenchRootView+Stage.swift:29–35`
- `WorkbenchRootView+Sheets.swift:27–45`
- `SidebarAccountModalSheet.swift:14–34,64–78`
- `MeshTwoFactorModalSheet.swift:46–62,109–113`
- `NetdNotice.swift:59–104,204–239,279–313`

Relevant local HIG guidance includes `accessibility.md › Vision` (“Convey information with more than color alone”), `layout.md › Adaptability`, `alerts.md › Buttons`, `feedback.md › Best practices`, and `writing.md › Best practices`.

Rendered contrast, actual accessibility frames, VoiceOver traversal, keyboard focus, and enlarged-text behavior remain unverified under the requested read-only constraints.

## 5. Hygiene and evidence verification

### Engineering hygiene

| Check | Result | Evidence |
|---|---|---|
| Tracked scope | PASS | 39 files, +2,531 / −506 |
| Untracked Swift scope | PASS | Five files, 1,953 lines inspected |
| Total changed/added Swift files | PASS | 37 tracked + 5 untracked = 42 |
| Swift ≤500 lines | PASS | Largest changed file is 497 lines |
| macOS SwiftUI views ≤350 lines | PASS | Largest is `MeshNetworkView.swift`, 338 lines |
| Controller size | PASS | `MeshDaemonController.swift`, 468 lines |
| `git diff --check` | PASS | Independently executed against specified baseline |
| Untracked whitespace/conflict markers | PASS | Separate source scan |
| Boolean LaunchAgent wrappers deleted | PASS | No remaining `start()` or `restart()` wrappers |
| LaunchAgent `lastError: String?` deleted | PASS | Typed `lastFailure` exclusively |
| Legacy combined Mesh banner API deleted | PASS | Independent symbol search |
| Single mock operation history | PASS | `AirTTYNetdLifecycleTestSupport.swift:32,72–101` |
| Modified lock discipline | PASS | Injected handlers and continuation notifications execute outside modified lock bodies |
| Single notice presentation owner | PASS | All four surfaces use `NetdNoticeCallout` |
| Single confirmation semantics owner | PASS | `NetdRestartConfirmationTarget` |
| Added test sleeps or `Task.yield()` | PASS | Zero added occurrences |
| Error-handling hygiene | QUALIFIED | Scratch cleanup retains `try?` at `NetdNoticeAuthLifecycleTests.swift:473`. Existing best-effort peer refresh remains. |
| Localization catalog | PASS | 2,643 keys, zero missing English localization entries |
| Catalog diff | PASS | +663 / −0, 39 added bilingual entries |
| MAS conditional compilation | PASS by inspection | Direct process and control-socket fixtures remain excluded |
| Unwired actions | PASS | Source inspection and recorded standards gate |
| System network configuration | PASS | No mutation introduced |

### New Swift file sizes

| File | Lines |
|---|---:|
| `NetdNoticeTestSupport.swift` | 497 |
| `NetdNoticeAuthLifecycleTests.swift` | 484 |
| `NetdNoticeVisibilityUITests.swift` | 482 |
| `NetdNoticeRestartAndFeedbackTests.swift` | 223 |
| `NetdNoticeRecoveryAndFeedbackTests.swift` | 267 |

### Recorded headless verification

I independently inspected `.build/test-all/20261226-114645-85802/summary.txt`, its source snapshots, step records, and relevant logs.

| Check | Verified result |
|---|---|
| Baseline HEAD | `5f6962a83684b5291e85c2640d673dd02b9669a1` |
| Start/end source snapshots | **Identical** |
| Current source versus recorded snapshots | **Exact match** |
| Apple standards | PASS, 31 advisory warnings |
| English catalog coverage | PASS, 0/2,643 missing |
| Data isolation | PASS |
| Unwired hooks | PASS, 151 scanned / 139 wired / 12 allowlisted |
| Go file size | PASS |
| SSHMonKit | 1,256 passed / 0 failed / 2 skipped |
| SwiftTerm | 312 passed / 0 failed / 7 skipped |
| Direct hello package regression | PASS, `logs/swift-sshmonkit.log:248–249` |
| Selected required tests | PASS |
| macOS App tests | DESELECTED |
| Overall verdict | **PARTIAL, exit 0** |

The recalculated source fingerprints match the recorded run.

| Fingerprint | SHA-256 |
|---|---|
| Source status | `df908dd0619be66ef5db4742b4a35876d141af3b3c2b80bb19325b0d32a6ac69` |
| Unstaged diff | `a14ef8d366bac1c7d1925fc6db2a8a5e56e6afb76470b2989471b9c99f5065cd` |
| Five untracked sources | `42c4f60752c5d96e10e20846354a091bed00a4f3b8bf81e15b5b91c16f72c4ae` |

The recorded headless run is **non-stale**.

### Build-for-testing evidence

Both latest Xcode build manifests and corresponding activity logs were inspected.

| Track | Recorded result | Errors | Warnings |
|---|---|---:|---:|
| Direct | PASS | 0 | 7 |
| MAS | PASS | 0 | 4 |

Three Direct warnings originate in the new tests.

- `NetdNoticeRecoveryAndFeedbackTests.swift:123` — unused `childA`.
- `NetdNoticeRecoveryAndFeedbackTests.swift:167` — `publishedSocketFD` mutated after capture by a sendable closure.
- `NetdNoticeRestartAndFeedbackTests.swift:179` — `sockB` mutated after capture by a sendable closure.

These are recorded compiler warnings. I found no demonstrated runtime failure attributable to them.

## Final disposition

**REQUEST_CHANGES — P0: 0 | P1: 0 | P2: 1**

The two Round 5 deterministic failures are closed. The production implementation and source-level HIG gate pass this review.

The remaining correction is confined to Direct application-level regression coverage for login-stage control-protocol failures.

Full Direct and MAS acceptance remains pending. Keep `BACKLOG.md:201,299` open until those gates pass. The separate duplicate-bundle registration issue at `BACKLOG.md:300` remains appropriately documented.

No live verification was performed during the `HandsOnSignedD` session.