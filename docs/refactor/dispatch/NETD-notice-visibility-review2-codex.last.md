# Round 2 — Adversarial Code Review

**Verdict: REQUEST_CHANGES**  
**P0: 1 | P1: 7 | P2: 1**

The implementation fixes several Round 1 defects, including destructive exit-113 retries, child replacement protection, cached-upgrade renegotiation, and the registration callback lock violation. However, managed restart confirmation still permits terminating a replacement daemon, and the new epoch regression test cannot establish the behavior it claims to verify.

I reviewed all 19 tracked diffs against `5f6962a83684b5291e85c2640d673dd02b9669a1` and all three task-related untracked Swift files. I also compared the split tests with the Round 1 source preserved in the review transcript.

No files were modified. No builds, GUI tests, live daemon operations, LaunchAgent operations, or user-data access were performed.

## 1. Round 1 finding closure

| Round 1 item | Status | Evidence and conclusion |
|---|---|---|
| P0-1 — Destructive restart binding | **PARTIAL** | `NetdNotice.swift:88–103`, `NetdNoticeCallout.swift:31–43,236–240`, `MeshDaemonController+NetdNotices.swift:43–71,101–159`. Immutable capture and child identity validation are correct. Managed generation remains insufficient. See P0-1 below. |
| P0-1 — Exit-113 destructive retry | **CLOSED** | `DaemonLaunchAgentController.swift:270–275,310–315`. Both recovery kickstarts are non-destructive. Verified against `com.airtty.netd.plist:26–27` and `MacDaemonLifecycleTests+LaunchAgentRegister.swift:314–329`. |
| P1-1 — Workbench feedback | **PARTIAL** | `NetdNoticeCallout.swift:26–69,86–96,155–165`, `MeshDaemonController+NetdLifecycle.swift:61–79`. Both presentations render feedback. Its lifetime remains incorrect. |
| P1-2 — 2FA ownership and dismissal | **PARTIAL** | `MeshDaemonController+Authentication.swift:19–20,66–83,115–154,197–205`. Held-ensure cancellation is fixed. A transport failure during the actual login request still becomes an OTP error. |
| P1-3 — Exit-113 status and bounded recovery | **PARTIAL** | `DaemonLaunchAgentController.swift:251–325`, `MeshDaemonController+NetdNotices.swift:118–127`. The redundant managed kickstart is removed. The second 113 still bypasses status and cancellation validation before unregistering. |
| P1-4 — Cached upgrade and logout | **CLOSED** | `MeshDaemonController.swift:410–422`, `MeshDaemonController+NetdLifecycle.swift:88–100`, `MeshDaemonController+Authentication.swift:239–243`, `NetdNoticeTestSupport.swift:136–152`. Both production paths now use the appropriate recovery/adoption mechanism. |
| P1-5 — Epoch bootstrap | **PARTIAL** | `MeshDaemonController.swift:328–332,383–403`. Production retry intent is correctly associated with successful reads. The regression test is defective. |
| P1-6 — External callback under lock | **CLOSED** | `AirTTYNetdLifecycleTestSupport.swift:114–129,131–145,154–165`. Handler invocation happens outside the lock, followed by a state-only commit. |
| P2-1 — Accessibility and narrow layout | **PARTIAL** | `NetdNoticeVisibilityUITests.swift:44–47,206–247`, `NetdNoticeTestSupport.swift:237–283`. Stronger role, enabled-state and press checks exist. Dismissal and overflow assertions remain insufficient. |
| P2-2 — Coalescing hang | **CLOSED** | `NetdNoticeTestSupport.swift:56–74`, `NetdNoticeAuthLifecycleTests.swift:73–110`. Unexpected extra requests fail immediately. |
| P2-3 — Background approval copy | **CLOSED** | `NetdNotice.swift:33–34`, `MacDaemonLifecycleTests+LaunchAgentRegister.swift:96`, `MacDaemonLifecycleTests+RunModes.swift:155`. Correctly distinguishes quitting from closing a window, consistent with `ApplicationDelegate.swift:336–345`. |
| Test file size | **CLOSED** | The three new files contain 285, 387 and 297 lines respectively. All are below 500 lines. |
| BACKLOG | **CLOSED** | `docs/refactor/BACKLOG.md:201,299–300`. Both visibility items remain open pending acceptance. Cross-path rebinding remains separately documented. |

The responsive session-list path also preserves the atomic netd restart contract in `P2-11-interface.md:1155–1162`.

## 2. Blocking and remaining findings

### P0-1 — Managed confirmation can still terminate a replacement daemon

**Locations**

- `MeshDaemonController+NetdNotices.swift:56–61,109–121`
- `MeshDaemonController+NetdLifecycle.swift:131–146,283–313`
- `DaemonLaunchAgentController.swift:251–275,303–315`

The managed confirmation captures `daemonLifecycleGeneration`. That counter advances on successful adoption, explicit destructive restart and child lifecycle events. A managed recovery that starts a replacement but fails compatibility negotiation does not advance it.

**Concrete counterexample**

1. Managed daemon A reports `upgradeRequired(.localNetd)`. The user opens its restart confirmation, capturing generation G.
2. A disappears while the confirmation remains pending.
3. An automatic ensure encounters exit 113, registers the LaunchAgent and starts replacement B.
4. B also reports `upgradeRequired(.localNetd)`, which is possible in the documented duplicate-bundle scenario.
5. `presentIncompatibleNetd` records the same notice. No successful `adoptDaemon` occurs, so the generation remains G.
6. The user confirms the original dialog. Both the notice and generation checks pass.
7. `restartDetailed()` executes `kickstart -k` against B.

The confirmation was issued for A. B can have different live sessions.

The non-destructive retry fixes the original immediate `RunAtLoad` defect, but the broader confirmation-binding invariant remains broken.

**Required structural correction**

Make managed daemon identity and confirmation validity properties of the lifecycle owner. A recovery that replaces or loses the known managed instance must invalidate outstanding confirmations even when the replacement never reaches compatible status. Where identity is uncertain, refuse the destructive operation and require fresh confirmation.

The existing `AirTTYControlSocketIdentity` in `MeshDaemonController+DaemonReadiness.swift:7–20` is relevant to the design. An application-side counter advanced only by successful adoption cannot establish instance continuity.

Add a deterministic managed A → exit 113 → incompatible B → confirm A test. Assert zero destructive kickstarts against B.

Also migrate the remaining notice-only confirmation callers and remove `restartNetd(confirmed notice:)` at `MeshDaemonController+NetdNotices.swift:74–84`. It allows callers to reconstruct a target at execution time.

**This is the second round of the same ownership defect.** Under `AGENTS.md:36–43`, the appropriate next step is an ownership redesign before further local guards are added.

---

### P1-1 — Exit-113 probe can unregister after approval revocation or cancellation

**Location:** `DaemonLaunchAgentController.swift:260–291`

The non-destructive probe correctly protects an already-restored job when it succeeds. Its 113 failure branch falls directly through to `unregister()`.

The following sequence remains possible.

| Step | Result |
|---|---|
| Initial kickstart | 113 |
| Authoritative status | `.enabled` |
| Registration | Throws |
| Refreshed status | `.enabled` |
| Non-destructive probe | User revokes approval during the await, probe returns 113 |
| Current implementation | Calls `unregister()` and then attempts registration again |

The status refresh at line 262 predates the asynchronous probe. The cancellation check at line 290 occurs after unregistering.

`testKickstartExit113WhenApprovalRevokedSkipsRegistrationAndFallsBack` at `MacDaemonLifecycleTests+LaunchAgentRegister.swift:300–308` covers revocation during the initial kickstart only.

**Required correction:** Have the recovery owner make its unregister decision using the result and current authoritative status of the completed probe. Cancellation or non-enabled status must end that transition without unregistering.

Add ordered-sequence coverage for revocation and cancellation during the probe, plus approval changes during the final retry.

---

### P1-2 — A daemon failure during `loginWithTOTP` still invalidates the OTP input

**Locations**

- `MeshDaemonController+Authentication.swift:85–95,114–154`
- `MeshTwoFactorModalSheet.swift:109–113,169–180`
- `MeshIPCClient.swift:69–78,229–245`

The ensure-failure transfer has been removed successfully. The actual authentication request still has a separate error-classification problem.

**Counterexample**

1. The challenge is open.
2. Ensure succeeds.
3. The daemon disconnects before responding to `loginWithTOTP`.
4. The real IPC client throws `MeshIPCError.daemonUnavailable` or `.timedOut`.
5. `presentIncompatibleNetd` returns false.
6. The condition at line 142 succeeds because `isTOTPModalPresented` is true.
7. The daemon failure is written to `totpModalError`. The view clears the entered code and marks the OTP field invalid.
8. Later successful daemon adoption cannot clear that error.

The new test at `NetdNoticeAuthLifecycleTests.swift:133–153` exercises generic daemon failure during ensure and upgrade failure during login. It misses generic transport failure during login.

**Required correction:** Classify daemon transport failures in the lifecycle owner consistently across ensure and authentication requests. Reserve `totpModalError` for authentication and input failures.

Test successful ensure followed by a failed login transport, then successful status recovery.

---

### P1-3 — Lifecycle feedback has incorrect replacement and recovery semantics

**Locations**

- `MeshDaemonController+NetdLifecycle.swift:61–79,131–146,164–178`
- `MeshDaemonController+NetdNotices.swift:19–28,120–125,169–181`
- `MeshDaemonController.swift:459–477`

The new presentation properties are computed projections of the existing shared banner storage. The view no longer duplicates that storage, which is a good improvement. The controller still lacks a consistent feedback lifetime.

**Failure A — Duplicate-bundle guidance disappears without recovery.**

A confirmed restart that returns the same incompatible daemon produces the useful guidance at `+NetdNotices.swift:125`.

The next automatic ensure encounters the same incompatibility. `recordLifecycleNotice` unconditionally calls `clearDaemonLifecycleErrorBannerIfNeeded()`, removing the guidance even though the problem remains unresolved.

**Failure B — Refusal feedback survives successful restart.**

`restartThroughNetd` records `.sessionsChanged` with `isError: false`. A subsequent successful restart returns true without clearing it. Successful adoption also clears only error banners.

The existing sequence in `MacDaemonLifecycleTests+RunModes.swift:220–231` demonstrates the necessary setup. After a successful second restart, Workbench can still say “本机会话已变化，未执行重启。”

An unrelated `.operation` banner can also overwrite lifecycle feedback because both projections share a single mutable slot.

**Required correction:** Define feedback by its meaning and invalidation condition. Repeated observation of an unchanged incompatibility should preserve its guidance. Successful recovery or a superseding action should retire obsolete results. Independently scoped account feedback must not erase an unresolved lifecycle result.

Add tests for both sequences.

---

### P1-4 — The epoch bootstrap regression test is vacuous and can time out

**Locations**

- `NetdNoticeAuthLifecycleTests.swift:225–257`
- `NetdNoticeTestSupport.swift:99–112,202–206`
- `AirTTYTestWait.swift:107–124`
- `MeshDaemonController.swift:383–403`

There are four independent problems within this test.

1. **The scripted failure is deleted.** Lines 226–230 enqueue the intended failure and successes. Line 231 immediately calls `setStatusResult`, which executes `queuedStatusResults.removeAll()` at support line 105.

2. **The first two revisions can coalesce.** Both are yielded before establishing that the first read started or failed. The production refresh queue intentionally merges pending refreshes.

3. **The wait can observe no dependencies.** `ipc.refreshPeersCalls` is an ordinary lock-protected counter. When it is zero, `&&` short-circuits before reading observable `controller.status.loggedIn`. `withObservationTracking` may therefore subscribe to nothing and wait until its deadline.

4. **The final assertion can run too early.** Awaiting `observer.value` establishes completion of the link observer. The independent status-refresh task may still be processing the third revision.

Additionally, `NetdNoticeTestSupport.swift:205` converts a failed mock status into a fabricated running daemon through `try?`.

**Required correction:** Use explicit request and completion events. Release the first read with failure, establish that bootstrap has not occurred, deliver the next revision, observe successful bootstrap, then ensure the third refresh has completed before asserting the final count.

The production change appears correct for the stated Round 1 scenario. The test currently provides no reliable regression protection.

---

### P1-5 — The UI tests do not prove sheet dismissal or narrow-width containment

**Locations**

- `NetdNoticeVisibilityUITests.swift:38–46,69–84,156,239–257,263–285`
- `NetdNoticeTestSupport.swift:237–283`
- `WorkbenchRootView.swift:247–255`

Two assertions are materially weaker than their descriptions.

**Sheet dismissal**

The test named `testSidebarAccountModalSheetShowsActionableNoticeAndPreservesLifecycleErrorOnClose` calls `mesh.clearOperationBanner()` directly at line 71. It never closes the sheet or executes its actual dismissal callback. Reintroducing `mesh.clearBanner()` into `SidebarAccountModalSheet.closeSheet()` would not fail this test.

**420-point containment**

The narrow test gives the root an explicit `.frame(width: 420)` and then asserts that the root's `fittingSize.width` is at most 421.

SwiftUI children can overflow a fixed-width frame while the enclosing frame continues to report exactly 420 points. The actual Workbench clips the stage at `WorkbenchRootView.swift:254–255`.

The test therefore cannot detect the horizontal overflow it claims to prevent.

There are also remaining synchronization and locale risks. The mounted windows are never ordered, snapshots follow synchronous layout calls, and the Chinese title sentinels rely on an implicit locale despite English translations at `Localizable.xcstrings:6540–6547,29718–29725`.

**Required correction:** Exercise real dismissal, constrain the actual stage or measure rendered descendant geometry, explicitly control the test locale, and synchronize on the expected rendered state. Retain the new AX press assertions.

The strict Login Items and feedback-dismissal presses at lines 213–236 are meaningful improvements.

---

### P1-6 — The test split removed existing authentication regression coverage

**Evidence**

The Round 1 source preserved in `docs/refactor/dispatch/NETD-notice-visibility-review1-codex.md:3882–3907,3941–3966` contains `testAuthenticateBlockedByUnresponsiveAndLockedNetdAndStaleBundleRestartGuidance`.

It covered three distinct behaviors.

| Round 1 behavior | Round 2 coverage |
|---|---|
| Authentication blocked by managed startup timeout, with actionable `.unresponsive` | **Removed** |
| Restart still encounters incompatible duplicate bundle | Retained in `NetdNoticeAuthLifecycleTests.swift:344–367` |
| Authentication blocked by child exit 75, with `.lockedByAnotherProcess` | **Removed** |

The existing lower-level lifecycle tests at `MacDaemonLifecycleTests+RunModes.swift:165–191` and `MacDaemonLifecycleTests+Process.swift:164–195` exercise ensure directly. They do not establish the authentication behavior of the removed cases.

The prior stale-bundle recovery assertions have also been moved into UI-dependent coverage.

**Required correction:** Restore the two authentication-level cases and keep stale-bundle recovery coverage at controller level. Assert that login was never invoked, busy state returned to idle, and the correct notice and available action remain visible.

This violates the requested zero-weakened-tests requirement even though the file-size split itself is appropriate.

---

### P1-7 — Newly global notices bypass English localization

**Locations**

- `NetdNotice.swift:31–46,113–117,125–141`
- `NetdNoticeCallout.swift:42–43,116–125,183–193`
- `MeshDaemonController+NetdNotices.swift:125`
- `AppLanguageStore.swift:47–53,105–112`
- `scripts/check-apple-standards.sh:133–153`

The new global presentation renders Chinese notice strings and confirmation text using `Text(verbatim:)`. Action titles are also passed as runtime `String` values.

An English-language Workbench therefore displays Chinese recovery guidance, Chinese restart actions and Chinese explanations of possible session termination.

The reported zero-missing-English check examines existing string catalog entries. It cannot detect untranslated verbatim strings that never enter the catalog.

**Required correction:** Localize the controller's presentation messages, action titles and confirmation text through the existing language mechanism. Preserve dynamic counts and system-provided error details. Exercise both supported languages in the notice UI tests.

The destructive confirmation explanation makes this a user-visible correctness issue.

---

### P2-1 — The LaunchAgent mock maintains redundant operation histories

**Location:** `AirTTYNetdLifecycleTestSupport.swift:30–38,69–73,114–164`

`recordedEvents` is now maintained alongside `kickstartRequests`, `registrations` and `unregistrations`.

Each registration and kickstart updates multiple independent representations of the same event history. The current writes are consistent, but future scripted failures can introduce divergence.

Use the ordered event log as the source for operation counts and kickstart projections. Preserve separate state only where it describes something the event log does not represent.

## 3. Apple HIG five-lens re-audit

**Overall rating — Needs work.**

**Critical = 0 confirmed by source inspection. High = 2.** The requested design gate is not satisfied.

The terminal-first placement remains a good design decision. The strip consumes space only when there is information to show, and the shared callout gives the four surfaces a consistent presentation.

| Lens | Result | Assessment |
|---|---|---|
| Accessibility | **0 confirmed Critical** | Text plus symbols communicate severity. Decorative icons are hidden from accessibility. Compact controls are 26 pt high and text is 11.5 pt. VoiceOver traversal, keyboard focus and actual geometry remain unverified. |
| Platform conventions | **0 High** | Native confirmation dialog, destructive role, Cancel action and top-of-stage placement are appropriate. Workbench and Settings agree on 436/460 pt sheet widths. |
| Visual design and craft | **0 confirmed High** | Adaptive semantic colors, restrained styling and multiline text are appropriate. Narrow-stage containment remains unproven. |
| Interaction and feedback | **1 High** | Managed confirmation can refer to a replaced daemon. Lifecycle guidance can disappear before recovery, while obsolete refusal feedback can survive success. |
| Content and writing | **1 High** | The revised background approval wording is accurate. English users still receive untranslated recovery instructions and destructive-action explanations. |

### Contrast calculation

Using the repository's sRGB palette values in `Appearance.swift:45–49,104–109,192–204,230–237`, including the 8% tint background and callout opacity:

| Presentation | Light | Dark |
|---|---:|---:|
| Card text | 10.30:1 | 11.92–11.95:1 |
| Workbench strip text | 12.84:1 | 13.87–13.91:1 |

These exceed the 4.5:1 normal-text threshold under the source-level compositing assumptions. They are not rendered screenshot measurements.

### Local HIG basis

- `accessibility.md › Vision` — “Convey information with more than color alone.”
- `layout.md › Adaptability` — “Design a layout that adapts gracefully and consistently.”
- `alerts.md › Buttons` — “If there’s a destructive action, include a Cancel button.”
- `feedback.md › Best practices` — “Show people when a command can’t be carried out and help them understand why.”
- `writing.md › Best practices` — “Write clear error messages.”

The shared callout, restrained palette, native confirmation dialog and zero-spacing Workbench parent should be preserved.

## 4. Hygiene verification

| Check | Result | Evidence |
|---|---|---|
| Entire tracked diff and three new Swift files | PASS | 19 tracked diffs and three task-related untracked files inspected |
| Read-only constraints | PASS | No edits, builds, GUI tests or live service interaction |
| Production Swift ≤500 lines | PASS | Largest changed production file is `MeshDaemonController.swift`, 489 lines |
| SwiftUI views ≤350 lines | PASS | Largest changed view is `MeshNetworkView.swift`, 338 lines |
| Test files ≤500 lines | PASS | Largest changed test support file is 444 lines |
| Test responsibility split | PASS | Fixtures 285, controller tests 387, UI tests 297 |
| Modified lock bodies | PASS | Registration, kickstart and unregister handlers execute outside locks |
| Single notice view owner | PASS | All four surfaces use `NetdNoticeCallout` |
| Single lifecycle feedback ownership | **FAIL** | Authentication transport errors and feedback invalidation remain inconsistent |
| Zero redundant state | **FAIL** | Redundant mock histories |
| Confirmation binding | **FAIL** | Managed replacement can retain the captured generation |
| Exit-113 non-destructive retry | PASS | All recovery kickstarts use `restarting: false` |
| Exit-113 transition safety | **FAIL** | Probe failure can proceed to unregister using stale approval state |
| Redundant post-restart kickstart | PASS | Shared readiness verification replaces the second ensure |
| Non-113 speculative registration | PASS | Ordinary initial kickstart failures bypass registration recovery |
| Cached-upgrade renegotiation | PASS | Shared recovery-aware status probe |
| Epoch bootstrap regression protection | **FAIL** | Scripted failure erased, observation and completion barriers defective |
| Zero weakened tests | **FAIL** | Two authentication cases removed |
| Zero test `sleep` / `Task.yield()` | PASS | No occurrences in the six changed or new test files |
| Zero fake buttons | PASS by inspection | Login Items, retry, restart and dismissal have real implementations |
| Healthy strip footprint | PASS by inspection | Conditional body and zero-spacing parent. Runtime verification pending |
| 420 pt containment | **UNPROVEN** | Fixed outer frame masks descendant overflow |
| Data isolation | PASS by inspection | Scratch roots, injected IPC and mock LaunchAgent services |
| System network changes | PASS | None introduced |
| `git diff --check` | PASS | Independently checked |
| Direct build-for-testing | REPORTED PASS | Coordinator-provided result |
| MAS build-for-testing | REPORTED PASS | Coordinator-provided result. Conditional exclusions also inspected |
| Standards and Swift packages | PARTIAL | Existing summary independently inspected |
| macOS application tests | PENDING | Intentionally deferred |
| Full direct and MAS acceptance | PENDING | Neither full acceptance track established |

### Acceptance boundary

The recorded `.build/test-all/20261226-102538-15347/summary.txt:10–12,67,78–96` establishes:

- Source consistency confirmed.
- Apple standards, data isolation, unwired hooks and Go file-size checks passed.
- SSHMonKit passed 1,256 tests with zero failures.
- SwiftTerm passed 312 tests with zero failures.
- macOS application tests were deselected.
- Overall conclusion remains **PARTIAL**.

The build-for-testing results establish compilation. They cannot establish runtime correctness of the new application tests.

## 5. Review disposition

**REQUEST_CHANGES — P0: 1 | P1: 7 | P2: 1**

The most important remaining issue is managed restart identity. The controller must invalidate confirmation when the underlying managed instance changes, including unsuccessful recovery into another incompatible daemon.

Because this repeats Round 1's target-binding defect, follow the repository's second-round redesign rule in `AGENTS.md:36–43`. Resolve the ownership model, restore deterministic regression coverage, and retain the honest partial-acceptance boundary until hands-on testing permits the full application gates.