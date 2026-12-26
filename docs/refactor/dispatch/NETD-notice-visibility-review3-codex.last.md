# Round 3 — Adversarial Code Review

## 1. Verdict

**REQUEST_CHANGES — P0: 1 | P1: 5 | P2: 2**

The structural redesign resolves several important Round 2 defects. The independent feedback stores, deterministic bootstrap barriers, non-destructive exit-113 retries, and child identity validation are substantial improvements.

The remaining blocker is managed restart identity. An unavailable socket identity still authorizes a destructive restart when both observations return `nil`. Additional defects affect authentication error classification, localization, approval transitions, and daemon readiness.

I inspected all 21 tracked diffs against `5f6962a83684b5291e85c2640d673dd02b9669a1` and all four task-related untracked Swift files. I compared the complete localization catalog semantically against the baseline.

**Read-only constraints observed.** No files were modified, builds or tests executed, GUI interactions performed, or live daemon, launchd, SMAppService or user-data operations attempted.

## 2. Round 2 finding closure table

| Round 2 finding | Status | Evidence and assessment |
|---|---|---|
| **P0-1 — Managed restart identity** | **PARTIAL** | `NetdNotice.swift:114–134`, `MeshDaemonController+NetdNotices.swift:72–112,130–148,181–194`, `MeshDaemonController+NetdLifecycle.swift:163–168,296–312,440–443,455–463`. Epoch advancement covers incompatible replacement. Child identity is validated correctly. The notice-only overload is gone. Missing socket identities remain unsafe. |
| **P1-1 — Exit-113 probe transition** | **CLOSED** for the reported sequence | `DaemonLaunchAgentController.swift:276–298,323–330`, `NetdNoticeRestartAndFeedbackTests.swift:275–297`, `NetdNoticeTestSupport.swift:269–334`. Cancellation and authoritative approval are checked before unregistering. The successful-probe transition has a separate remaining defect. |
| **P1-2 — Authentication transport failures** | **PARTIAL** | `MeshDaemonController+Authentication.swift:115–163,235–249,264–277`, `NetdNoticeAuthLifecycleTests.swift:116–169`. The reported unavailable and timeout failures are correctly separated. Other genuine daemon protocol failures still invalidate OTP input. |
| **P1-3 — Feedback ownership and lifetime** | **CLOSED** for the reported sequences | `MeshDaemonController.swift:66–72`, `MeshDaemonController+NetdLifecycle.swift:147–168`, `MeshDaemonController+NetdNotices.swift:17–55,213–229`, `NetdNoticeRestartAndFeedbackTests.swift:192–239,244–271`. Independent storage and typed invalidation address both original counterexamples. |
| **P1-4 — Deterministic epoch bootstrap** | **CLOSED** | `MeshDaemonController.swift:332–336,387–411`, `NetdNoticeTestSupport.swift:61–107,143–155,247–255`, `NetdNoticeAuthLifecycleTests.swift:229–289`. Explicit replies, peer-refresh events and completion barriers establish the intended ordering. |
| **P1-5 — Real dismissal and narrow containment** | **PARTIAL** | `NetdNoticeVisibilityUITests.swift:17–24,80–90,260–275,360–384`, `NetdNoticeTestSupport.swift:352–395`. Real dismissal and locale control are restored. The narrow-layout assertions can still pass without establishing descendant coverage or wrapping. |
| **P1-6 — Authentication regression coverage** | **CLOSED** | `NetdNoticeAuthLifecycleTests.swift:295–320,323–366`, `NetdNoticeRestartAndFeedbackTests.swift:192–239`. Managed timeout, genuine lock contention, zero login calls, idle busy state and controller-level recovery coverage are restored. |
| **P1-7 — English localization** | **PARTIAL** | `Localizable.xcstrings:41242–41784`, `NetdNotice.swift:32–58,144–184`, `NetdNoticeCallout.swift:26–46`, `NetdNoticeVisibilityUITests.swift:289–355`. All 32 new entries exist in both languages. Raw daemon errors bypass translation, and stored feedback retains its original language. |
| **P2-1 — Redundant mock histories** | **CLOSED** | `AirTTYNetdLifecycleTestSupport.swift:30–35,66–95,118–169`. Operation counts and kickstart projections derive from `recordedEvents`. Handlers execute outside the lock. |

**Closure totals — 5 closed, 4 partial.**

The three new replacement tests at `NetdNoticeRestartAndFeedbackTests.swift:18–43,50–95,101–139` correctly cover their stated replacement scenarios.

## 3. New and remaining findings

### P0-1 — Two missing socket identities authorize a destructive managed restart

**Locations**

- `NetdNotice.swift:118–122`
- `MeshDaemonController+DaemonReadiness.swift:13–20`
- `MeshDaemonController+NetdNotices.swift:85–94,139–148`
- `MacDaemonLifecycleTests+RunModes.swift:165–191`

Managed confirmation stores an optional socket identity. Its execution check accepts:

```swift
currentSocket == expectedSocket
```

Swift considers two absent optional values equal.

`AirTTYControlSocketIdentity.init?(path:)` returns `nil` whenever `lstat` fails or the path does not name a socket. Consequently, an absent path and an inaccessible path are indistinguishable from each other.

**Concrete counterexample**

1. Managed daemon A is unresponsive, and its control socket cannot be identified.
2. The user opens confirmation, capturing `(epoch: G, socketIdentity: nil)`.
3. An external replacement occurs without an intervening controller ensure.
4. The replacement's control path is also unavailable to the App, for example following directory removal or loss of access.
5. The controller still has the same notice and epoch.
6. Both socket observations are `nil`, so the check passes and `kickstart -k` targets the current launchd job.

The two observations establish no instance continuity.

This is also demonstrable without a timing race. `MacDaemonLifecycleTests+RunModes.swift:165–191` creates no managed socket and expressly expects the destructive kickstart to occur.

Round 2's requirement was explicit at `NETD-notice-visibility-review2-codex.last.md:58–60` that uncertain managed identity must refuse destructive execution.

**Required structural correction**

Make positive managed identity evidence part of the destructive authorization model. An unidentified job must have a safe recovery path that cannot terminate an unidentified running replacement. Preserve the F.3 unresponsive recovery requirement, escalating the identity contract for architectural adjudication if necessary.

Add deterministic coverage for missing-to-missing identity and failed identity lookup, alongside the existing real socket replacement test. Assert zero destructive kickstarts when continuity cannot be established.

The responsive `POST /v1/restart` path should remain unchanged. Its session-set validation is consistent with `P2-11-interface.md:1155–1162`.

---

### P1-1 — Daemon decoding and control-protocol failures still invalidate OTP input

**Locations**

- `MeshDaemonController+Authentication.swift:123–163,235–249`
- `MeshTwoFactorModalSheet.swift:109–113,169–180`
- `MeshIPCClient.swift:235,248–254`
- `AirTTYControlNegotiator.swift:248–260`
- `AirTTYConnectionHTTP.swift:305–307`
- `InProcessMeshIPCClient.swift:232–247`

The new classifier explicitly excludes `.decodingFailed`. It also recognizes only two categories of `AirTTYConnError`.

There are real daemon-originated failure paths outside that classification.

| Failure | Actual error | Current result during 2FA |
|---|---|---|
| HTTP 200 with malformed daemon status JSON | `MeshIPCError.decodingFailed` | OTP marked invalid |
| Missing control instance header | `AirTTYConnError(.internal, stage: .channel)` | OTP marked invalid |
| Stale control response | `AirTTYConnError(.internal, stage: .channel)` | OTP marked invalid |
| MAS bridge returns an invalid response | `.apiError(500, ...)` or `.decodingFailed` | OTP marked invalid |

For example, ensure succeeds and the login response cannot be decoded. The error bypasses `isDaemonTransportFailure`, reaches the condition containing `isTOTPModalPresented`, and populates `totpModalError`. The sheet then clears `otpCode`.

The user receives an incorrect indication about their authentication input.

**Required correction**

Preserve the distinction between daemon/protocol failures and authentication rejections at the IPC error boundary. Route daemon failures through lifecycle feedback across Direct and MAS. Avoid classifying arbitrary server-side HTTP 500 responses as local transport failures.

Extend `NetdNoticeAuthLifecycleTests.swift:148–169` with malformed successful responses, control-instance failures and the actual in-process adapter.

---

### P1-2 — Exit-113 recovery trusts stale approval after a successful probe or retry

**Locations**

- `DaemonLaunchAgentController.swift:270–284,310–330`
- `MeshDaemonController+NetdLifecycle.swift:311–319,334–356`
- `NetdNoticeTestSupport.swift:316–331`
- `NetdNoticeRestartAndFeedbackTests.swift:275–297`

The corrected failure branches refresh authoritative approval. Both success branches return `.started` immediately.

A successful launchctl request establishes that the operation succeeded at execution time. Approval can change while the asynchronous request completes.

**Concrete counterexample**

1. Initial kickstart returns 113.
2. Registration throws while status remains enabled.
3. The non-destructive probe starts successfully.
4. Approval is revoked before its completion reaches the controller.
5. The probe returns normally, and recovery returns `.started`.
6. The caller proceeds with managed readiness despite the service now requiring approval.

If the job has stopped, the eventual result can be `.unresponsive` with a restart action instead of `.needsBackgroundApproval` with Login Items and child fallback.

The same defect exists in the successful final retry.

The new test double always throws after changing status at `NetdNoticeTestSupport.swift:323–325`, so it cannot expose either success case.

**Required correction**

Have the recovery owner resolve completed kickstart attempts consistently using cancellation and authoritative service status. Preserve the bounded recovery sequence and non-destructive retries.

Add successful-probe and successful-final-retry scenarios where status changes to `.requiresApproval` during the await.

---

### P1-3 — Confirmed child restart bypasses the authoritative run-mode decision

**Locations**

- `MeshDaemonController+NetdNotices.swift:181–203`
- `MeshDaemonController+NetdLifecycle.swift:53–64,248–280,370–395`
- `MacDaemonLifecycleTests+Process.swift:236–255,261–297`
- Baseline `5f6962a8:MeshDaemonController+NetdNotices.swift:54–66`

The previous child restart completed by calling the normal ensure implementation. The new path calls `ensureChildDaemon()` directly after the confirmed child exits.

This skips `resolveRunMode()`.

**Concrete counterexample**

1. Background approval is pending, so the App owns child A.
2. A becomes unresponsive. The user opens its restart confirmation.
3. The user enables background running in System Settings.
4. The original confirmation remains valid for A.
5. The App closes A's parent pipe and waits for its exit.
6. `ensureChildDaemon()` runs with the stale `.withApp` mode and approval notice.

If managed netd already answers, the controller adopts it while retaining `.withApp` and the obsolete approval notice. Otherwise, it can launch another App-owned child despite background approval.

This violates the handoff behavior defined in `P2-11-interface.md:1101–1109,1167–1169`.

**Required correction**

After a confirmed child has exited, return ownership selection to the normal run-mode decision. Preserve the managed restart's shared readiness path so that managed recovery does not regain its redundant kickstart.

Add a test combining the existing unresponsive-child restart and approval-handoff scenarios. Verify `.managed`, cleared approval guidance, no second child, and a non-destructive managed start.

---

### P1-4 — Managed readiness can wait for a third socket after the replacement is already ready

**Locations**

- `MeshDaemonController+NetdLifecycle.swift:334–356`
- `MeshDaemonController+DaemonReadiness.swift:22–42,63–85`
- `MeshDaemonController+NetdNotices.swift:148–155`

This is an inherited readiness defect now shared by the explicit restart and exit-113 recovery paths.

The implementation obtains `failedSocket` **after** the asynchronous status probe fails.

**Concrete counterexample**

1. Managed startup begins while socket A is stale or absent.
2. The initial status probe encounters a connection failure.
3. Replacement B publishes its ready socket before the failing probe resumes on the main actor.
4. `failedSocket` captures B.
5. `waitForAppearance(replacing: B)` requires another socket identity.
6. B remains healthy, and no further replacement occurs.
7. The deadline expires and the user receives `.unresponsive`.

The filesystem watcher correctly registers before checking for changes. Its comparison baseline is already wrong in this sequence.

**Required correction**

Bind the readiness baseline to the socket observation preceding the probe. Ensure the readiness owner recognizes publication during the suspended request.

A deterministic regression test can hold the first status response, publish a scratch socket, then release the original failure and make the next read succeed. Verify adoption without requiring another publication.

---

### P1-5 — English lifecycle feedback still exposes Chinese application-owned strings

**Locations**

- `MeshDaemonController+Authentication.swift:128,273`
- `MeshDaemonController+NetdLifecycle.swift:93–96,124–125,359–360,410–414`
- `MeshIPCProtocol.swift:26–47`
- `NetdNotice.swift:105–108,131–133`
- `NetdNoticeCallout.swift:26–46,89–95,158–164`
- `NetdNoticeVisibilityUITests.swift:289–355`

The catalog additions are correct. I independently verified:

- 2,604 baseline keys
- 2,636 current keys
- 32 additions
- Zero removed or semantically changed existing entries
- Zero missing English localizations

The remaining defect is the rendering path.

`MeshIPCError.errorDescription` provides Chinese literals. Authentication passes those strings through `cleanLabel` and `nonEmptyDaemonError`, neither of which performs localization. The feedback is then rendered verbatim.

For example, an English 2FA session encountering `.daemonUnavailable` receives:

> 本地组网守护进程（sshmon-netd）尚未就绪。

An English translation already exists at `Localizable.xcstrings:25802–25816`. That translation is never requested by this path.

There is also a live-language-switch defect. `NetdLifecycleFeedback.message` and `NetdRestartConfirmationTarget.confirmation` are already-resolved strings. Observing `resolvedLanguageCode` causes reevaluation, but cannot translate those stored values again.

The English test only exercises the localized sessions-changed result. Its negative assertion at line 355 checks two Chinese substrings and would miss the daemon-unavailable text above.

**Required correction**

Keep application-owned lifecycle feedback in a form that can resolve against the current language. Preserve dynamic arguments and genuine external diagnostics. Keep confirmation identity immutable while deriving its display text from the captured semantic target.

Exercise actual transport failures under English and a Chinese-to-English switch while feedback remains visible.

---

### P2-1 — The 420-point test still permits false-positive containment and wrapping

**Locations**

- `NetdNoticeVisibilityUITests.swift:260–275,360–384`
- `NetdNoticeTestSupport.swift:352–371,391–415`
- `NetdNoticeCallout.swift:179–207`
- `SettingsNeutralButtonStyle.swift:11–15`

The removal of the outer fixed frame is a meaningful improvement. Three measurement weaknesses remain.

1. **The root is counted as a descendant.** `collectNode(root, ...)` records the hosting view's own accessibility frame. The nonempty assertion can therefore pass without discovering any notice text or button frames.

2. **The height assertion does not establish wrapping.** The compact button is 26 points high and the strip adds 12 points of vertical padding. A single unwrapped row already reaches 38 points. The test mounts two notices and requires only `height > 34`.

3. **The effective width is never checked.** The assertion compares descendants against the hosting view's reported frame without establishing that its final width remains 420 points.

The windows are also never ordered, and snapshots immediately follow synchronous layout calls. Runtime reliability remains unverified.

**Required correction**

Measure the actual 420-point hosting bounds, require the expected narrow-window text and button elements with nonempty frames, exclude the root from descendant measurements, and compare narrow versus wide rendered text height for the same sufficiently long message.

Synchronize on the expected rendered accessibility state.

The real Cancel press at `NetdNoticeVisibilityUITests.swift:85–90` correctly addresses the previous dismissal defect.

---

### P2-2 — Obsolete combined-banner compatibility API remains

**Locations**

- `MeshDaemonController.swift:38–41,66–72`
- `MeshDaemonController+NetdNotices.swift:23–48`
- `MacDaemonLifecycleTests+LaunchAgentRegister.swift:374–381`

The independent stores are correct. The implementation retains an explicitly named compatibility projection:

```swift
var bannerMessage: String {
    daemonLifecycleFeedback?.message ?? operationBanner?.message ?? ""
}
```

It also retains `bannerIsError`, `bannerSource`, the `.daemonLifecycle` branch of `setBanner`, and `clearBanner()`.

The old combined clear operation still clears both independent owners. I found no production caller requiring it, and no remaining production `.daemonLifecycle` setter caller. The combined projections primarily support existing test assertions.

This leaves an avoidable route for reintroducing the original ownership defect and conflicts with `AGY-CODE-RULES.md:20,26`.

**Required correction**

Migrate remaining controller assertions to the appropriate typed feedback or operation banner. Remove the obsolete combined clear and lifecycle-setting paths. Keep operation-specific presentation and lifecycle-specific presentation independently accessible.

## 4. Apple HIG five-lens re-audit

**Overall rating — Needs work.**

**Critical = 0 confirmed by source inspection. High = 2.**

The shared, conditional strip suits a terminal-first application. It keeps recovery information near the working surface and disappears when healthy. The remaining High findings concern interaction safety and understandable error feedback.

| Lens | Result | Assessment |
|---|---|---|
| Accessibility | **0 confirmed Critical** | Text and distinct symbols convey severity. Decorative icons are hidden. Compact controls meet the desktop minimum. Actual VoiceOver traversal, keyboard focus and large-text geometry remain unverified. |
| Platform conventions | **0 High** | Native confirmation dialog, destructive role, Cancel action and 436/460-point sheet alignment are appropriate. |
| Visual design and craft | **0 confirmed High** | Restrained semantic colors, multiline messages and zero-spacing integration are appropriate. The narrow-layout test still needs stronger evidence. |
| Interaction and feedback | **1 High** | Uncertain restart identity, stale approval decisions and erroneous OTP invalidation undermine reliable user control. |
| Content and writing | **1 High** | English notice and confirmation templates are present, but real daemon failures and retained feedback can remain Chinese. |

### Contrast and sizing

I recalculated the source-level contrast using `Appearance.swift:45–49,104–109,192–204,230–237`, the 8% tint backgrounds and callout text opacity.

| Presentation | Light | Dark |
|---|---:|---:|
| Card text | 10.30:1 | 11.92–11.95:1 |
| Workbench strip text | 12.84:1 | 13.87–13.91:1 |

These exceed the 4.5:1 normal-text threshold under the palette compositing assumptions. They are calculated values. Rendered measurements remain pending.

The 11.5-point notice text and 26-point compact button height exceed the local HIG desktop minima of 10 points and 20 points respectively.

### Local HIG references

- `accessibility.md › Vision` — “Convey information with more than color alone.”
- `layout.md › Adaptability` — “Design a layout that adapts gracefully and consistently.”
- `alerts.md › Buttons` — “If there’s a destructive action, include a Cancel button.”
- `feedback.md › Best practices` — “Show people when a command can’t be carried out and help them understand why.”
- `writing.md › Best practices` — “Write clear error messages.”

Preserve the shared callout, restrained typography, native destructive confirmation and conditional Workbench placement.

## 5. Hygiene table

| Check | Result | Evidence |
|---|---|---|
| Entire tracked diff | PASS | 21 tracked files inspected, including the pre-existing `AGENTS.md` change |
| Four untracked Swift files | PASS | All four inspected in full |
| Production Swift ≤500 lines | PASS | Largest is `MeshDaemonController+NetdLifecycle.swift`, 493 lines |
| macOS SwiftUI views ≤350 lines | PASS | Largest is `MeshNetworkView.swift`, 338 lines |
| Test files ≤500 lines | PASS | Largest is `AirTTYNetdLifecycleTestSupport.swift`, 448 lines |
| New test responsibility split | PASS | Support 418, authentication 385, restart 299, UI 395 lines |
| Modified lock discipline | PASS | Mock registration, kickstart and unregister handlers execute outside locks. Peer-refresh continuations are yielded outside locks. |
| Single mock operation history | PASS | `AirTTYNetdLifecycleTestSupport.swift:66–95,118–169` |
| Single notice view owner | PASS | All four production surfaces use `NetdNoticeCallout` |
| Independent feedback storage | PASS | `MeshDaemonController.swift:66–72` |
| Complete removal of obsolete banner API | **FAIL** | P2-2 |
| Notice-only restart overload removed | PASS | No remaining declaration or caller |
| Child confirmation identity | PASS | Epoch and exact child handle verified inside serialized operation |
| Managed confirmation identity | **FAIL** | P0-1 |
| Atomic responsive-session restart | PASS | `MeshDaemonController+NetdNotices.swift:123–129,213–229` |
| Exit-113 non-destructive recovery | PASS | Both recovery kickstarts use `restarting: false` |
| Exit-113 bounded retry | PASS | No recursive recovery or unbounded local retry |
| Failed-probe approval and cancellation | PASS | `DaemonLaunchAgentController.swift:276–298` |
| Successful-probe approval transition | **FAIL** | P1-2 |
| Non-113 speculative registration | PASS | Ordinary initial kickstart failures bypass registration recovery |
| Redundant managed restart kickstart | PASS | Shared readiness verification avoids the extra start |
| Child restart ownership selection | **FAIL** | P1-3 |
| Readiness publication ordering | **FAIL** | P1-4 |
| Cached-upgrade renegotiation | PASS | Shared `probeDaemonStatus` path |
| Epoch bootstrap regression protection | PASS by inspection | Explicit request, response and completion barriers |
| Authentication regression coverage restored | PASS | Both previously removed cases present |
| Zero test `sleep` / `Task.yield()` | PASS | Zero occurrences across the eight changed or new test files |
| Zero swallowed errors | QUALIFIED | Mock fabrication removed. Production bootstrap retains `try?` at `MeshDaemonController.swift:357`, and scratch teardown uses `try?` at `NetdNoticeAuthLifecycleTests.swift:374`. |
| Zero fake buttons | PASS by inspection | Login Items, retry, restart and dismissal all reach real implementations |
| Healthy strip zero footprint | PASS by inspection | Conditional body and zero-spacing parent. Runtime verification pending |
| 420-point containment | **UNPROVEN** | P2-1 |
| Localization catalog completeness | PASS | 2,636 keys, zero missing English entries |
| Runtime localization completeness | **FAIL** | P1-5 |
| Catalog diff hygiene | ADVISORY | 53,486 changed lines collapse to 544 additions with whitespace ignored. Preserve baseline formatting to reduce review and merge noise. |
| MAS conditional compilation | PASS by inspection | Direct-only socket and service operations remain conditionally excluded |
| Data isolation | PASS by inspection | Scratch fixtures, injected IPC and mock services |
| System network configuration | PASS | No changes introduced |
| `git diff --check` | PASS | Independently verified |
| Direct build-for-testing | REPORTED PASS | Coordinator-provided result |
| MAS build-for-testing | REPORTED PASS | Coordinator-provided result |
| macOS application tests | PENDING | Intentionally deferred |
| Full Direct and MAS acceptance | PENDING | Neither full acceptance track established |

### Acceptance boundary

I independently inspected `.build/test-all/20261226-104658-34332/summary.txt:10–16,69–73,82–115` and the existing standards logs.

| Verification | Recorded result |
|---|---|
| Source consistency | Confirmed |
| Apple standards | PASS |
| Data isolation | PASS |
| Unwired hooks | PASS — 151 scanned, 139 wired, 12 allowlisted |
| Go file-size check | PASS |
| SSHMonKit | 1,256 passed, 0 failed, 2 skipped |
| SwiftTerm | 312 passed, 0 failed, 7 skipped |
| macOS application tests | DESELECTED |
| Overall conclusion | **PARTIAL**, exit 0 |

Compilation and package tests provide useful evidence. The new application-level regression tests have no runtime acceptance evidence yet.

## Final disposition

**REQUEST_CHANGES — P0: 1 | P1: 5 | P2: 2**

The redesign has improved ownership substantially. The remaining managed restart defect requires architectural resolution under `AGENTS.md:36–43`, particularly the relationship between unidentified jobs and authorization to terminate sessions.

Keep both visibility backlog entries open pending correction and full dual-track acceptance. The separate duplicate-bundle cross-path registration problem remains appropriately recorded at `BACKLOG.md:300`.