**Verdict: REQUEST_CHANGES**  
**P0: 1 | P1: 6 | P2: 3**

The implementation addresses the original invisible-login failure and correctly handles several exit-113 recovery scenarios. However, destructive restart confirmation, Workbench feedback, 2FA error ownership, and recovery consistency still have blocking defects.

Reviewed the working tree against `5f6962a8`, including the untracked test file. No files were modified, and no builds, tests, or GUI operations were executed during this review.

## P0 — Blocking

### P0-1. A confirmed restart can terminate a different daemon generation

**Locations**

- `App/macOS/Mesh/Views/NetdNoticeCallout.swift:18–21,166–167`
- `App/macOS/Mesh/MeshDaemonController+NetdNotices.swift:33–73`
- `App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift:17–29`
- `App/macOS/Mesh/DaemonLaunchAgentController.swift:228–248`

`ConfirmedRestart` captures the notice and confirmation text. For `.unresponsive` and incompatible `.restartPending(sessions: nil, ...)`, neither value identifies the daemon being confirmed.

The controller validates the notice **before** entering `runExclusiveLifecycleOperation`. That operation can suspend behind an existing ensure, after which the restart uses the current `runMode` and `spawnedDaemon` without validating the original target.

**Concrete counterexample**

1. Child A becomes unresponsive. The user opens its restart confirmation.
2. An automatic recovery ensure starts.
3. The user confirms while that ensure is suspended. The notice validation passes.
4. Recovery replaces A with healthy child B and clears the notice.
5. The queued restart resumes, reads B from `spawnedDaemon`, and closes B's parent pipe.

The user never confirmed terminating B.

Exit-113 recovery creates a related problem. A confirmed `kickstart -k` returning 113 re-registers the agent and retries with `restarting: true`. The bundled plist has `RunAtLoad = true` (`Config/LaunchAgents/com.airtty.netd.plist:26–27`), so registration can already have started a replacement daemon. The retry can terminate that replacement.

**Required structural fix**

- Have the lifecycle owner issue an immutable restart target when confirmation opens, including ownership and daemon-generation identity where available.
- Validate that target inside the serialized operation immediately before destructive execution.
- Reject changed targets with visible feedback.
- After recovering a missing job, use a non-destructive start. The original job was absent.
- Preserve the existing atomic `confirmedSessions` path for responsive daemons.

Add deterministic tests that replace a child while confirmation is pending, and that exercise confirmed restart through exit 113 with a newly launched replacement.

This violates the confirmation-binding rule in `AGY-CODE-RULES.md`.

## P1 — Required changes

### P1-1. Workbench actions can still fail silently

**Locations**

- `App/macOS/Workbench/WorkbenchRootView+Stage.swift:29–33`
- `App/macOS/Mesh/Views/NetdNoticeCallout.swift:27–45`
- `App/macOS/Mesh/MeshDaemonController+NetdNotices.swift:35–44,63–64,82–85,98–104`
- `App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:69–80`

The Workbench renders `mesh.netdNotices`. It never renders `mesh.bannerMessage`.

Several important outcomes exist exclusively in the banner.

| Failure | Workbench result |
|---|---|
| Confirmed restart encounters the same incompatible bundle | Original restart notice remains. Duplicate-bundle guidance is invisible. |
| Confirmed sessions change | The user cannot see why restart was refused. |
| `kickstart` exits 1 | The detailed failure is invisible. |
| Both kickstart attempts exit 113 | A banner is generated, but the Workbench can remain completely empty. |

This reproduces the underlying visibility defect on the newly added surface.

**Fix:** Make lifecycle feedback a single controller-owned presentation model consumed by all four surfaces. Include lifecycle operation results alongside actionable notices, with explicit rules for replacement and recovery. Keep unrelated account-operation banners scoped to their appropriate surfaces.

Add Workbench assertions for actual failed actions and the resulting feedback.

### P1-2. 2FA transfers lifecycle failures into stale, potentially invisible state

**Locations**

- `App/macOS/Mesh/MeshDaemonController+Authentication.swift:19,65–81,190–197`
- `App/macOS/Mesh/Views/MeshTwoFactorModalSheet.swift:50–71,119–123,183–190`
- `App/macOS/SharedUI/Controls/SettingsModalSheet.swift:108,171–179`
- `App/Tests/SSHMonAppTests/NetdNoticeVisibilityAndAuthTests.swift:151–156`

The authentication controller captures `inTwoFactorModal` before suspension. When ensure fails, it copies `bannerMessage` into `totpModalError` and clears the original banner.

This creates two concrete failures.

**Failure A — Silent dismissal race**

The user can close the challenge using its header button or Escape while ensure is pending. The challenge is canceled and the login form returns. The suspended authentication then writes the failure into the now-hidden `totpModalError` and clears the visible banner.

**Failure B — Stale recovery**

A generic daemon failure becomes a 2FA error. A subsequent successful `adoptDaemon` clears lifecycle errors, but cannot clear the transferred error. The modal continues showing a daemon failure and marks the OTP input invalid despite successful daemon recovery.

The new test explicitly requires this problematic transfer.

**Fix:** Keep lifecycle failures owned by the lifecycle controller. Reserve `totpModalError` for challenge and input failures. Bind challenge submission to its originating authentication attempt so cancellation invalidates pending work. Remove the string-comparison deduplication at `MeshTwoFactorModalSheet.swift:58`.

Test cancellation during a held ensure and successful recovery while the challenge remains open.

### P1-3. Exit-113 recovery trusts stale service status and can repeat destructive registration work

**Locations**

- `App/macOS/Mesh/DaemonLaunchAgentController.swift:202–253`
- `App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:50–59`
- `App/macOS/Mesh/MeshDaemonController+NetdNotices.swift:52–64,80–81`

The retry is locally bounded, and ordinary non-113 failures correctly bypass recovery. The surrounding transition still has three weaknesses.

1. The 113 handler checks `isPlistBundled` but never refreshes the enabled status before resubmitting.
2. Any thrown `register()` error immediately leads to `unregister()`, even if approval status changed or another registration restored a working job during the asynchronous kickstart.
3. A failed retry leaves the cached status unchanged. If approval was revoked during the retry, the caller continues treating the agent as enabled and reports a managed-mode failure instead of falling back.

Additionally, a successful confirmed restart calls `performEnsureDaemonRunningIfNeeded()` again. That performs another registration decision and another managed kickstart. The existing regression test explicitly expects `[false, true, false]` at `MacDaemonLifecycleTests+RunModes.swift:190`. A 113 on that additional start can trigger another complete recovery sequence within one user operation.

**Fix:** Give the LaunchAgent owner a typed, bounded operation result that distinguishes successful start, approval required, unavailable registration, cancellation, and failed start. Refresh authoritative status at recovery transitions, avoid unregistering a restored service, and separate post-restart readiness verification from initiating another start.

Cover both `start()` and `restart()` with ordered call-sequence assertions, including approval changes during recovery and failed unregister.

### P1-4. Status refresh bypasses the existing incompatible-daemon recovery mechanism

**Locations**

- `App/macOS/Mesh/MeshDaemonController.swift:410–420`
- `App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:89–103,145–149`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYControlNegotiator.swift:121–143,218`
- `App/macOS/Mesh/MeshDaemonController+Authentication.swift:232–235`

`probeDaemonStatus` correctly handles cached `.upgradeRequired(.localNetd)` by renegotiating. `readDaemonStatus` calls `client.status` directly.

The real negotiator immediately throws a cached upgrade failure until renegotiation occurs.

**Counterexample:** An incompatible netd subsequently restarts itself into a compatible version. `refreshStatusSilently()` can continue returning the cached incompatibility and preserving the restart notice without contacting the replacement.

The new test at `NetdNoticeVisibilityAndAuthTests.swift:68–73` changes the mock's status directly to success. That bypasses the real cache semantics.

Separately, successful logout still uses `applyStatus(next)` instead of `adoptDaemon(next)`, allowing an obsolete lifecycle notice to survive a successful daemon response.

**Fix:** Route authoritative status reads through one recovery-aware probe and adoption path. Exercise a mock that keeps throwing the cached upgrade error until `renegotiateControl()` succeeds. Cover successful logout after a lifecycle failure.

### P1-5. The modified bootstrap logic can permanently skip initial peer synchronization

**Locations**

- `App/macOS/Mesh/MeshDaemonController.swift:327–333,348–359,396–403`

The change to `finishLinkRefresh` adds a `refreshedStatus` requirement. However, the observer records `bootstrappedEpoch` before refresh succeeds.

**Counterexample**

1. A logged-in daemon connects with epoch E.
2. The first status read times out.
3. `finishLinkRefresh` returns immediately.
4. A later revision successfully refreshes daemon status.
5. That revision does not carry bootstrap intent, and epoch E was already marked bootstrapped.

The explicit peer refresh and local-network authorization bootstrap can be skipped for the entire epoch.

This is an unrelated behavioral regression introduced alongside the lifecycle cleanup changes.

**Fix:** Retain bootstrap intent until a successful authoritative refresh consumes it. Associate completion with the relevant epoch. Add a deterministic first-read-fails, second-read-succeeds test.

### P1-6. New test infrastructure invokes an external callback while holding `NSLock`

**Location**

`App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift:102–112`

```swift
try lock.withLock {
    ...
    status = try registerHandler(registrations)
}
```

`registerHandler` is an injected closure. It can reenter the mock, including by reading `registerCalls` or changing status, causing a nonrecursive-lock deadlock.

The adjacent `kickstart` implementation at lines 115–127 already demonstrates the appropriate pattern.

**Fix:** Capture the attempt number and handler under the lock, invoke the handler outside the lock, then commit its result under the lock. Alternatively, use a scripted sequence of registration results owned entirely by the mock.

This directly violates the repository's explicit lock-body discipline.

## P2 — Non-blocking findings

### P2-1. Accessibility snapshots do not yet establish rendered visibility or working actions

**Locations**

`App/Tests/SSHMonAppTests/NetdNoticeVisibilityAndAuthTests.swift:295–323,375–396,425–464,486–562`

The snapshot collector traverses accessibility children and native subviews immediately after `layoutSubtreeIfNeeded()`.

The approach has several limitations.

- A never-ordered window may expose a different accessibility hierarchy from a presented window.
- SwiftUI text and buttons can be represented by virtual accessibility elements, without corresponding native subviews.
- A matching string does not establish an enabled button role or a functioning action.
- Negative assertions can pass when accessibility traversal returns nothing.
- The Workbench test uses a 1080-point window and never establishes a 420-point terminal stage.

**I cannot establish a deterministic AX failure from source alone.** These are unresolved runtime risks.

Use a known-positive accessibility sentinel, bounded observation-driven synchronization, role and enabled-state assertions, and a genuine action invocation. Exercise the narrow stage explicitly.

### P2-2. The coalescing regression test can hang when coalescing regresses

**Locations**

`App/Tests/SSHMonAppTests/NetdNoticeVisibilityAndAuthTests.swift:83–105,585–598`

Only the first status request receives a response. If login starts an unexpected second request, `await loginTask.value` waits indefinitely before reaching the assertion that checks the request count.

Use the repository's `withAirTTYTestDeadline` helper with an unblock path, or make unexpected subsequent gate requests fail immediately.

### P2-3. Background approval copy misstates session lifetime

**Locations**

- `App/macOS/Mesh/NetdNotice.swift:33–34`
- `App/macOS/App/ApplicationDelegate.swift:336–344`
- `App/macOS/Mesh/MeshDaemonController+NetdNotices.swift:21–25`

The message says closing a window requires background approval to preserve sessions. Closing the last window explicitly leaves the application running. The relevant distinction is quitting the application.

Suggested copy:

> 允许 AirTTY 在后台运行，退出 App 后也能保留本机会话。

Update the matching assertion in `MacDaemonLifecycleTests+LaunchAgentRegister.swift:95`.

## Apple HIG five-lens audit

**Overall rating — Needs work.** The compact conditional strip is a good fit for a terminal-first application. The principal weakness is incomplete feedback after user actions.

| Lens | Assessment | Evidence |
|---|---|---|
| Accessibility | No confirmed Critical finding. Runtime verification outstanding. | Meaningful text, decorative symbols hidden, 11.5 pt typography and 26 pt compact controls exceed the skill's macOS minimums. AX traversal and keyboard operation require execution. |
| Platform conventions | No confirmed High layout violation. | Top-of-stage placement, native confirmation dialog, destructive role and explicit Cancel are appropriate. |
| Visual craft | No confirmed High finding. | Adaptive colors, restrained hierarchy, wrapping text and fixed-width actions. Narrow-window rendering remains unverified. |
| Interaction | **High** | Invisible Workbench results and the 2FA dismissal race undermine reliable feedback. Destructive target binding also fails the engineering safety requirement. |
| Content and writing | Medium | Approval copy confuses closing a window with quitting the application. Duplicate-bundle guidance is unavailable on the Workbench. |

Relevant local HIG references:

- `accessibility.md › Vision` — “Strive to meet color contrast minimum standards.”
- `layout.md › Adaptability` — “Design a layout that adapts gracefully and consistently.”
- `feedback.md › Best practices` — “Consider integrating status feedback into your interface.”
- `writing.md › Best practices` — “Write clear error messages.”
- `alerts.md › Buttons` — “If there’s a destructive action, include a Cancel button.”

Calculated from the repository's palette values in `SharedUI/Styles/Appearance.swift:45–49,104–109,192–204`, normal light/dark notice text has approximately **10.3:1–13.9:1** contrast using sRGB alpha compositing. That exceeds the 4.5:1 target. This is a source-level calculation, not a rendered screenshot measurement.

## Hygiene verification

| Check | Result | Evidence |
|---|---|---|
| Read-only review | PASS | No edits, builds, GUI tests or daemon operations |
| Base revision | PASS | `5f6962a83684b5291e85c2640d673dd02b9669a1` |
| Production Swift ≤500 lines | PASS | Largest changed file is `MeshDaemonController.swift`, 481 lines |
| Changed SwiftUI views ≤350 lines | PASS | Largest is `WorkbenchRootView+Stage.swift`, 302 lines |
| Test file size | REVIEW | `NetdNoticeVisibilityAndAuthTests.swift` is 676 lines. Split fixtures and UI tests under the broader AGY file-size rule. |
| Zero test `sleep` / `Task.yield()` | PASS | No occurrences in the three audited test files |
| Deterministic waits | FAIL | Unexpected second status request can hang |
| Lock discipline | FAIL | Injected registration callback under `NSLock` |
| Test data isolation | PASS by inspection | Scratch roots, injected IPC, memory preferences, mock LaunchAgent. XCTest root validation rejects missing or unsafe overrides. |
| Single notice view owner | PASS | All four surfaces use `NetdNoticeCallout` |
| Single error owner | FAIL | Lifecycle errors transferred into `totpModalError` |
| Confirmation target binding | FAIL | Unknown-session restart lacks stable daemon identity |
| Fake buttons | PASS by inspection | All notice actions have backend implementations |
| Healthy strip zero footprint | PASS by inspection | Conditional body and zero-spacing parent stack. Runtime assertion pending. |
| Account sheet widths | PASS | Workbench and Settings both select 436/460 pt |
| Non-113 speculative registration | PASS | Ordinary kickstart errors bypass recovery |
| Exit-113 retry bound | PARTIAL | One retry per helper invocation. Full confirmed restart can initiate another start and recovery. |
| MAS conditional compilation | PASS by inspection | Child-launch fallback is conditionally excluded. No obvious new MAS compilation trap. |
| `git diff --check` | PASS | No tracked whitespace diagnostics |
| System network configuration | PASS | No relevant mutations introduced |
| Standards and package tests | PARTIAL | 1,256 SSHMonKit and 312 SwiftTerm passed |
| Direct and MAS build-for-testing | REPORTED PASS | Coordinator-provided result, not independently rerun |
| macOS application tests | PENDING | GUI execution intentionally deferred |
| Full dual-track acceptance | PENDING | Neither full acceptance track established |

The recorded `.build/test-all/20261226-095441-84789/summary.txt:10,78,85–86` explicitly reports **PARTIAL**, with macOS application tests deselected. The selected standards and package checks did pass.

## Round 1 acceptance boundary

The original notice placement work is substantially correct. Preserve the shared callout, coalesced ensure outcome, atomic session-list restart, and adaptive styling.

Before approval, resolve the destructive target-binding defect and all six P1 findings. Retain the existing duplicate-bundle backlog item for cross-path rebinding, while ensuring its current recovery guidance is actually visible in every surface offering restart.

The two visibility items marked complete in `docs/refactor/BACKLOG.md:200–201,299` are premature pending these corrections and runtime verification.

**Round 1 remains REQUEST_CHANGES.**