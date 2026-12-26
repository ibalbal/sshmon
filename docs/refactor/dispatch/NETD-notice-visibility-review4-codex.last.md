# Round 4 — Adversarial code review

## 1. Verdict

**REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 3**

The Round 3 destructive restart blocker is closed for the reported replacement scenarios. Positive LaunchAgent identity, non-destructive stopped-job recovery, approval revalidation, child handoff, and readiness ordering are substantial structural improvements.

Two user-visible defects remain. A genuine MAS bridge failure can still invalidate OTP input, and some application-owned lifecycle diagnostics still bypass live localization.

I inspected all **36 tracked file diffs** against `5f6962a83684b5291e85c2640d673dd02b9669a1`, all five specified untracked Swift files, and the relevant unchanged IPC, Go bridge, localization, and presentation dependencies.

**Read-only constraints observed.** No files were modified, builds or tests executed, GUI interactions performed, or live daemon, launchd, SMAppService, or user-data operations attempted.

## 2. Round 3 finding closure table

| Round 3 finding | Status | Evidence and assessment |
|---|---|---|
| **P0-1 — Positive managed identity** | **CLOSED** | `DaemonLaunchAgentController.swift:16–30,109–178`, `NetdNotice.swift:180–199`, `MeshDaemonController+NetdNotices.swift:53–104,121–160`. A destructive managed target requires PID and kernel start time. Missing sockets no longer establish continuity by themselves. `.indeterminate` refuses preparation, and `.stopped` permits only a non-destructive start. Tests at `NetdNoticeRestartAndFeedbackTests.swift:50–92,98–139,144–217`. |
| **P1-1 — Daemon/protocol error classification** | **PARTIAL** | `InProcessMeshIPCClient.swift:232–258`, `MeshDaemonController+Authentication.swift:110–125,231–246`, `MacAppStoreSandboxComplianceTests.swift:273–282`. Thrown bridge errors, malformed JSON, `.decodingFailed`, and channel errors are handled correctly. Valid Go error envelopes without HTTP status still become synthetic HTTP 500 errors. See P1-1 below. |
| **P1-2 — Approval after successful kickstarts** | **CLOSED** | `DaemonLaunchAgentController.swift:308–342,355–411`. Initial success, successful probe and successful final retry all resolve against cancellation and refreshed approval. Failure branches also refresh status. `NetdNoticeRecoveryAndFeedbackTests.swift:19–54` exercises all five stated transitions through `NetdNoticeTestSupport.swift:267–345`. |
| **P1-3 — Confirmed child restart handoff** | **CLOSED** | `MeshDaemonController+NetdNotices.swift:162–187`, `MeshDaemonController+NetdLifecycle.swift:35–63,234–265`. After the confirmed child exits, normal ownership selection runs again. Managed restart retains shared readiness without an additional kickstart. Regression coverage at `NetdNoticeRecoveryAndFeedbackTests.swift:111–141`. |
| **P1-4 — Readiness publication ordering** | **CLOSED** | `MeshDaemonController+NetdLifecycle.swift:311–325,345–372`, `MeshDaemonController+DaemonReadiness.swift:22–42,63–85`. Both paths capture the socket before suspension. The deterministic publication barrier at `NetdNoticeRecoveryAndFeedbackTests.swift:147–181` exercises the original counterexample. |
| **P1-5 — Live localization** | **PARTIAL** | `NetdNotice.swift:91–172,201–221`, `DaemonLaunchAgentController.swift:34–55`, `NetdNoticeCallout.swift:27–48`. Retained notice text, ordinary IPC failures and captured confirmation copy now resolve live. Startup and fallback diagnostics still lose semantic information. See P1-2. |
| **P2-1 — 420-point containment** | **PARTIAL** | `NetdNoticeTestSupport.swift:365–402`, `NetdNoticeVisibilityUITests.swift:257–285`. Root exclusion, actual host width and narrow-versus-wide text-height comparison are implemented. Button assertions still accept zero-height frames, and rendered-state synchronization remains incomplete. |
| **P2-2 — Combined banner API deletion** | **CLOSED** | `MeshDaemonController.swift:61–67`, `MeshDaemonController+NetdNotices.swift:17–37`, `SidebarAccountModalSheet.swift:35–60,70–77,177–183`, `MeshNetworkView.swift:201–211`. Independent operation and lifecycle storage is preserved. The old combined API has zero remaining Mesh references across `App/`. |
| **Catalog diff hygiene** | **CLOSED** | `Localizable.xcstrings:41241–41836`. Independently verified **+595 / −0**, 35 added keys, zero existing-key changes, zero removals and zero missing English localizations. |

**Closure totals — 5 closed, 3 partial, plus catalog hygiene closed.**

### Managed identity assessment

The implementation correctly separates the three authorization outcomes.

| Observed job | Permitted operation |
|---|---|
| Running with matching positive identity and socket observation | Confirmed `kickstart -k` |
| Confirmed stopped with no socket | Non-destructive `kickstart` |
| Indeterminate or changed identity | Refusal |

The responsive session-list path remains protected by netd's atomic session-set comparison at `MeshDaemonController+NetdNotices.swift:114–119,228–247` and `mesh/netd/daemon_restart.go:132–145`.

There is an unavoidable distinction between observing the launchd job and subsequently issuing a label-based command. The two operations are separate at `DaemonLaunchAgentController.swift:109–142,187–206`. I found no additional deterministic replacement counterexample within the approved F.1–F.3 architecture that warrants another P0. This review does not claim atomicity between those external operations.

The App sends no process signals and introduces no lock-file PID inspection.

## 3. New and remaining findings

### P1-1 — Valid MAS bridge error envelopes still invalidate OTP input

**Locations**

- `mesh/mobile/manager.go:38–45,239–242,297–307`
- `mesh/mobile/runtime.go:157–162`
- `AirTTYInProcessMeshControl.swift:50–57`
- `InProcessMeshIPCClient.swift:232–260,276–289`
- `MeshDaemonController+Authentication.swift:119–158,231–245`
- `MeshTwoFactorModalSheet.swift:109–113,169–180`

The new exception handling correctly distinguishes thrown bridge failures from HTTP responses. However, the production Go bridge also reports local failures by returning successfully encoded JSON.

For example, `jsonErrorString` produces an envelope equivalent to:

```json
{"ok":false,"error":"mobile runtime is closed"}
```

This is a real bridge response shape. It contains no HTTP status.

`InProcessMeshControlResponse.init(from:)` accepts that envelope and supplies `statusCode = 0`. Consequently, no `DecodingError` reaches the new catch block.

The adapter then executes:

```swift
let statusCode = response.statusCode > 0 ? response.statusCode : 500
```

The resulting `MeshIPCError.apiError` bypasses the daemon failure classifier.

**Concrete counterexample**

1. The status ensure succeeds while a 2FA challenge is active.
2. The embedded runtime becomes unavailable before the login request.
3. Go returns an `ok:false` error envelope without `statusCode`.
4. Swift synthesizes HTTP 500.
5. Authentication writes the bridge diagnostic into `totpModalError`.
6. The OTP sheet clears the entered code and presents it as invalid.

This reproduces the user-visible defect from Round 3 through a different, production-supported bridge representation.

The new test at `NetdNoticeAuthLifecycleTests.swift:174–206` exercises malformed payloads, invalid JSON and thrown exceptions. It omits the valid local-error envelope.

The Direct adapter also deserves coverage at the same boundary. `MeshIPCClient.swift:12–14` maps non-upgrade hello failures into `.apiError`, while `AirTTYControlNegotiator.swift:96–117` can propagate a raw hello `DecodingError`. Neither representation is recognized by the new classifier.

**Required structural correction**

Establish error provenance at the IPC adapter boundary.

- Preserve actual HTTP API responses, including genuine HTTP 500 responses.
- Represent bridge failures without an HTTP response as daemon/channel failures.
- Normalize Direct control-negotiation failures consistently.
- Exercise valid status-less Go error envelopes, an empty envelope, malformed hello data and genuine HTTP rejection through the actual adapters.

The authentication controller should consume that distinction without reconstructing error provenance from diagnostic strings.

### P1-2 — Startup and fallback diagnostics still retain untranslated application text

**Locations**

- `MeshDaemonController+DaemonReadiness.swift:45–55`
- `MeshDaemonController+NetdLifecycle.swift:250–264,332–335,383–389`
- `DaemonLaunchAgentController.swift:334–341`
- `NetdNotice.swift:37–38,98–106,123–134,153–165`
- `L10n.swift:162–185`

The new semantic representation works for ordinary `.daemonTransportError` and `.launchctlExitCode` feedback. Several other paths still convert typed failures into strings before presentation.

#### Counterexample A — Child exits before readiness

`AirTTYDaemonStartupError.exited` constructs this application-owned string:

```swift
"进程退出码 \(code)"
```

The lifecycle controller captures its resolved description and optionally appends log output. The presentation layer subsequently calls `L10n.tr` on the entire constructed string.

There is no matching catalog entry for that dynamic text. `L10n.tr` returns the original key when lookup fails.

A child exiting with status 23 therefore produces English feedback containing:

> Local mesh daemon failed to start (进程退出码 23)

This is directly represented by the existing regression scenario at `MacDaemonLifecycleTests+Process.swift:333–348`. Its assertions check the exit number without checking the English rendering.

#### Counterexample B — Failed readiness decoding

When the replacement socket answers with malformed status data, the readiness catch at `MeshDaemonController+NetdLifecycle.swift:332–335` converts `.decodingFailed(detail)` to a fully interpolated Chinese description.

This bypasses the dedicated localized `.decodingFailed` renderer at `NetdNotice.swift:153–159`.

#### Counterexample C — LaunchAgent failure during a status transition

At `DaemonLaunchAgentController.swift:334–341`, a failed kickstart accompanied by a transition to a non-enabled status other than `.requiresApproval` stores `error.localizedDescription` in the fallback reason.

`MeshDaemonController+NetdLifecycle.swift:261–264` preserves that resolved string. A subsequent language switch cannot reconstruct the original typed exit code.

**Required structural correction**

Keep startup failure causes, exit codes, IPC errors and external log details separate until presentation. Route them through one semantic error renderer, including LaunchAgent fallback reasons.

Preserve genuine external diagnostics verbatim. Translate the application's own templates and dynamically supplied values independently.

Extend the retained-language-switch test to cover child exit 23, readiness decoding failure and LaunchAgent fallback containing a numeric exit code.

### P2-1 — The MAS regression fixture can dispatch the wrong request

**Locations**

- `NetdNoticeAuthLifecycleTests.swift:176–206,407–418`
- `AirTTYInProcessMeshControl.swift:12–21`
- `MeshPrimitives.swift:36–43`
- `MacAppStoreSandboxComplianceTests.swift:462–468`

The test distinguishes status from login using a substring of the serialized request:

```swift
if reqJSON.contains("/v1/status")
```

The production request uses `JSONEncoder`, with no `.withoutEscapingSlashes` configuration. An encoded path such as `"\/v1\/status"` defeats this comparison.

When that happens, the status request receives the configured login failure. Authentication stops during ensure, so the intended login-stage failure is never exercised. The later recovery assertion can also fail.

Additionally, the helper injects the adapter through `ipcClient:`. Production MAS selects `inProcessClient:` at `ApplicationDelegate.swift:195`, which sets a different controller mode at `MeshDaemonController.swift:218–225`.

**Required correction**

Decode the request envelope and branch on its actual method and path. The existing mock at `MacAppStoreSandboxComplianceTests.swift:462–468` demonstrates the appropriate routing approach.

Use the production in-process initializer and assert that each scenario completes a successful status request followed by exactly one login request.

This is a source-level test defect. I did not execute the application test.

### P2-2 — Narrow-layout tests still permit incomplete button geometry

**Locations**

- `NetdNoticeTestSupport.swift:390–412,425–434`
- `NetdNoticeVisibilityUITests.swift:272–285,375–399`
- `WorkbenchLayoutMetrics.swift:34`

The new comparison of the same notice at different widths is meaningful. Excluding the root also resolves the previous false-positive descendant assertion.

Two weaknesses remain.

1. Both button assertions require only `frame.width > 0`. A button with positive width and zero height passes. The descendant-frame collector simultaneously excludes it because that collector requires positive height.
2. The hosting helpers immediately collect accessibility snapshots after synchronous layout. There is no barrier establishing that the expected updated accessibility elements and frames have been published.

The width assertion also follows `WorkbenchLayoutMetrics.minimumTerminalWidth`. That value currently equals 420, but changing the production constant would silently change what this regression test measures.

**Required correction**

Require nonempty, finite frames for both named actions. Assert the contractual width independently, establish the wide comparison width, and synchronize on the expected accessibility state before collecting geometry.

Retain the current non-root descendant traversal and rendered text-height comparison.

### P2-3 — Restart confirmation wording still has two owners

**Locations**

- `NetdNotice.swift:204–221,229–242,251–271`
- `NetdNoticeCallout.swift:35–48,236–252`
- `MacDaemonLifecycleTests+RunModes.swift:178–181,220,279`

`NetdRestartConfirmationTarget.confirmation` is now the correct semantic owner of confirmation wording.

However, `NetdNoticeAction.restartNetd(title:confirmation:)` independently computes and stores another confirmation string. Production presentation no longer consumes that associated confirmation value.

The two definitions already disagree in a concrete state.

| State | Action's confirmation | Captured target's confirmation |
|---|---|---|
| Managed, unresponsive, job confirmed stopped | All local sessions will end | Service starts without interrupting local sessions |

The displayed message uses the safer captured target. The old action-level representation nevertheless remains in production and existing test assertions.

The dialog title and affirmative button also always describe a destructive restart, even for `.managedStopped`, whose execution is explicitly non-destructive.

**Required correction**

Give the captured target sole ownership of confirmation wording and semantics. Keep the notice action responsible for offering the operation. Derive the dialog title, affirmative action and destructive role from the captured target.

Migrate the remaining assertions to verify the actual confirmation target and remove the obsolete associated confirmation string.

This follows `AGY-CODE-RULES.md:11–13,20,26`.

## 4. Apple HIG five-lens re-audit

**Overall rating — Needs work**

**Critical = 0 confirmed by source inspection. High = 2.**

The shared conditional notice strip is appropriate for a terminal-first application. Its placement keeps recovery information visible across windows while preserving the healthy workspace.

| Lens | Result | Assessment |
|---|---|---|
| Accessibility | **0 confirmed Critical** | Meaningful text accompanies severity icons. Decorative symbols are hidden. Notice text uses 11.5 pt, and compact buttons use 26 pt height. Runtime VoiceOver traversal, keyboard focus and enlarged-text behavior remain unverified. |
| Platform conventions | **0 High** | Native confirmation dialog, explicit Cancel, top-of-stage placement and 436/460-point account-sheet alignment are appropriate. Stopped-job confirmation semantics need the P2-3 adjustment. |
| Visual design and craft | **0 confirmed High** | Restrained semantic tints, multiline notice text and compact actions suit the Workbench. Conditional rendering and zero parent spacing preserve the healthy layout. Runtime narrow geometry remains pending. |
| Interaction and feedback | **1 High** | A genuine embedded-runtime failure can still clear an unrelated OTP value and incorrectly mark authentication input invalid. P1-1. |
| Content and writing | **1 High** | English templates are present, but application-owned startup diagnostics can still appear in Chinese after a language change. P1-2. |

### Source evidence

- `NetdNoticeCallout.swift:27–48,111–143,179–208` — conditional rendering, native confirmation, text, severity symbols and accessibility grouping.
- `SettingsNeutralButtonStyle.swift:9–26` — compact geometry, hover feedback, press feedback and Reduce Motion handling.
- `WorkbenchRootView+Stage.swift:29–35` — top placement in a zero-spacing stack.
- `WorkbenchRootView+Sheets.swift:27–45` — account-sheet width alignment.
- `SidebarAccountModalSheet.swift:14–34,64–78` and `MeshTwoFactorModalSheet.swift:46–62` — active-surface lifecycle visibility.

### Local HIG references

| Reference | Applicable guidance |
|---|---|
| `accessibility.md › Vision` | “Convey information with more than color alone.” |
| `accessibility.md › Mobility` | Desktop minimum control size is 20 × 20 pt. |
| `layout.md › Adaptability` | “Design a layout that adapts gracefully and consistently.” |
| `buttons.md › Content` | “Ensure that each button clearly communicates its purpose.” |
| `alerts.md › Buttons` | “If there’s a destructive action, include a Cancel button.” |
| `feedback.md › Best practices` | “Show people when a command can’t be carried out and help them understand why.” |
| `writing.md › Best practices` | “Write clear error messages.” |

The local HIG desktop typography minimum is 10 pt. The declared notice text and compact button height exceed their respective minimums. Rendered contrast, actual accessibility frames, light/dark appearances and keyboard navigation require runtime evidence.

The required **Critical = 0, High = 0** design gate remains unmet.

## 5. Hygiene table

| Check | Result | Evidence |
|---|---|---|
| Entire tracked diff | PASS | All 36 tracked files inspected, including the unrelated `AGENTS.md` change |
| Five untracked Swift files | PASS | All five inspected in full |
| Production Swift ≤500 lines | PASS | Largest changed production file is `AppModel+PanelsAndAppearance.swift`, **471 lines**. Largest changed Mesh controller file is 468 lines. |
| macOS SwiftUI views ≤350 lines | PASS | `MeshNetworkView.swift`, 338 lines |
| Tests ≤500 lines | PASS | `AirTTYNetdLifecycleTestSupport.swift`, 479 lines |
| New test file sizes | PASS | Support 442, authentication 420, restart 219, recovery 267, UI 410 |
| Modified lock discipline | PASS | `AirTTYNetdLifecycleTestSupport.swift:143–199`, `NetdNoticeTestSupport.swift:130–154,221–223,245–252,307–343`. Injected handlers and continuation notifications execute outside modified lock bodies. |
| Single mock operation history | PASS | `AirTTYNetdLifecycleTestSupport.swift:32,72–101,143–199` |
| Single notice presentation owner | PASS | All four production surfaces use `NetdNoticeCallout` |
| Independent operation/lifecycle feedback | PASS | `MeshDaemonController.swift:61–67`, `MeshDaemonController+NetdNotices.swift:17–37` |
| Combined banner API removal | PASS | Independent symbol search returned zero Mesh hits. Remaining identity-screen properties are unrelated. |
| Single confirmation-copy owner | **FAIL** | P2-3 |
| Positive managed restart identity | PASS | `MeshDaemonController+NetdNotices.swift:64–90,130–160` |
| Child restart identity | PASS | Exact child identity and epoch verified at `MeshDaemonController+NetdNotices.swift:162–175` |
| Responsive session-set atomicity | PASS | `mesh/netd/daemon_restart.go:132–145` |
| Non-destructive exit-113 recovery | PASS | Both recovery kickstarts use `restarting: false` at `DaemonLaunchAgentController.swift:377,407` |
| Bounded recovery | PASS | One resubmission sequence, at most one protective probe and one final start, no recursive recovery |
| Non-113 speculative registration | PASS | `DaemonLaunchAgentController.swift:308–317` |
| Approval revalidation | PASS | All completed kickstart success and failure paths reviewed |
| No redundant managed kickstart | PASS | `MeshDaemonController+NetdNotices.swift:195–211` |
| Child handoff after approval | PASS | `MeshDaemonController+NetdNotices.swift:175–187` |
| Socket baseline ordering | PASS | `MeshDaemonController+NetdLifecycle.swift:312–325,346–372` |
| Coalesced non-silent ensure | PASS by inspection | `MeshDaemonController+DaemonProcess.swift:13–45`, `MeshDaemonController+NetdLifecycle.swift:66–89` |
| Deterministic epoch bootstrap | PASS by inspection | `MeshDaemonController.swift:381–407`, `NetdNoticeAuthLifecycleTests.swift:267–324` |
| Authentication transport isolation | **FAIL** | P1-1 |
| MAS adapter regression coverage | **FAIL** | P2-1 |
| Zero new test `sleep` / `Task.yield()` | PASS | Zero additions across the tracked diff and all five new files |
| Literal zero across every changed test file | QUALIFIED | Pre-existing `Task.sleep` remains at `TerminalPerformanceBaselineBench+Pipeline.swift:142`, unchanged from baseline |
| Zero swallowed errors | QUALIFIED | Existing peer refresh `try?` remains at `MeshDaemonController.swift:352` and `MeshDaemonController+Authentication.swift:102`. Scratch teardown uses `try?` at `NetdNoticeAuthLifecycleTests.swift:409`. |
| Zero fake buttons | PASS by inspection | Login Items, registration retry, confirmed restart and feedback dismissal invoke their respective owners. Existing gate reports PASS. |
| Healthy Workbench zero footprint | PASS by inspection | Conditional body and zero-spacing parent. Runtime evidence pending. |
| 420-point containment | **PARTIAL** | P2-2 |
| Catalog completeness | PASS | 2,639 keys, zero missing English localizations |
| Catalog diff hygiene | PASS | +595 / −0, 35 additions, zero semantic changes to existing entries |
| Runtime semantic localization | **FAIL** | P1-2 |
| MAS conditional compilation | PASS by inspection | Direct process/socket operations remain conditionally excluded. Both test builds reported successful. |
| Data isolation | PASS by inspection | Scratch roots, injected IPC and mock LaunchAgent services |
| System network configuration | PASS | No mutation introduced |
| `git diff --check` | PASS | Independently verified against `5f6962a8` |
| Direct build-for-testing | REPORTED PASS | Coordinator-provided result |
| MAS build-for-testing | REPORTED PASS | Coordinator-provided result |
| macOS GUI application tests | PENDING | Intentionally deferred |
| Full Direct and MAS acceptance | PENDING | Neither complete acceptance track established |

### Acceptance evidence

I independently read `.build/test-all/20261226-111127-54427/summary.txt`.

| Step | Recorded result |
|---|---|
| Apple standards | PASS |
| Data isolation | PASS |
| Unwired hooks | PASS |
| Go file-size check | PASS |
| SSHMonKit | 1,256 passed, 0 failed, 2 skipped |
| SwiftTerm | 312 passed, 0 failed, 7 skipped |
| Selected required tests | PASS |
| Source consistency | Consistent |
| macOS application tests | DESELECTED |
| Overall conclusion | **PARTIAL**, exit 0 |

The recorded source-state inventory includes all five new Swift files. The selected package suites establish useful regression evidence. The application-level tests still lack runtime execution evidence, including the newly added MAS bridge and accessibility cases.

## Final disposition

**REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 3**

The managed restart identity redesign should be retained.

Under the repeated-rework discipline in `AGENTS.md:36–43`, the remaining authentication and localization defects warrant correction at their respective owners. Preserve error provenance through IPC and semantic diagnostic values through presentation. Additional message-string checks in authentication or isolated translation exceptions would perpetuate the underlying problems.

Keep the visibility entries at `BACKLOG.md:201,299` open pending correction and dual-track acceptance. The separate duplicate-bundle cross-path registration issue remains appropriately documented at `BACKLOG.md:300`.

No further live verification was attempted during the user's `HandsOnSignedD` session.