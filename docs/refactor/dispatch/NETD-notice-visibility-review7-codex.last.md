# Round 7 — Adversarial Code Review

## 1. Verdict

**APPROVE — P0: 0 | P1: 0 | P2: 0**

The remaining Round 6 finding is closed. All three new-test compiler warnings have been eliminated. I found no regression in the previously verified production, lifecycle, restart-safety, localization, or HIG invariants.

Reviewed against `5f6962a83684b5291e85c2640d673dd02b9669a1`, covering 39 tracked files and five untracked Swift test files within scope.

**Strict read-only constraints observed.** No files modified, builds or tests executed, GUI interactions performed, or live daemon, launchd, SMAppService, or AirTTY user-data operations attempted.

## 2. Round 6 Closure & Regression Verification

### R6 P2-1 — CLOSED

| Verification | Result | Independent evidence |
|---|---|---|
| HTTP request framing | PASS | `NetdNoticeTestSupport.swift:66–105` reads headers and the declared body length, parses the request line, and dispatches through `handler(method, path)`. |
| B1 hello routing | PASS | `NetdNoticeAuthLifecycleTests.swift:203–231` asserts exactly `GET /v1/conn/hello` for both failure scenarios. |
| B2 login routing | PASS | `:233–265` dispatches by exact method/path, rejects unexpected routes and asserts the complete ordered sequence. |
| Corrupt login JSON | PASS | `:240–241,268–273` verifies decoding failure, retained modal and empty OTP error. |
| Missing instance header | PASS | `:242–243,274–277` verifies the exact external diagnostic, retained modal and empty OTP error. |
| Genuine HTTP 500 | PASS | `:244–245,278–280` verifies `"Coordinator overloaded"` reaches the modal with no lifecycle feedback. |

The expected B2 sequence matches the production transport.

```text
GET  /v1/conn/hello
GET  /v1/status
POST /v1/auth/login
```

The successful hello fixture advertises all required baseline capabilities, and the status payload satisfies `MeshDaemonStatus` decoding.

### Missing-instance-header adversarial trace

I independently traced the new scenario through the production implementation.

| Location | Verified behavior |
|---|---|
| `AirTTYControlNegotiator.swift:231–250` | Missing response instance invalidates the cached hello and throws `protocolError("Missing AirTTY-Instance")`. |
| `AirTTYConnectionHTTP.swift:305–307` | Constructs `.internal` with `stage: .channel`. |
| `AirTTYConnectionErrors.swift:235–241` | Preserves the supplied diagnostic message. |
| `MeshIPCClient.swift:227–243` | Propagates the connection error without converting it into an API rejection. |
| `MeshDaemonController+Authentication.swift:119–125,242–244` | Classifies the channel failure as daemon transport feedback. |
| `MeshTwoFactorModalSheet.swift:109–113` | OTP clearing requires a transition to a nonempty modal error. |

**Regression sensitivity confirmed.** Removing `connError.stage == .channel` would cause this scenario to enter the authentication-error branch, violating the new assertions at `NetdNoticeAuthLifecycleTests.swift:275–277`.

This closes the exact Round 6 counterexample.

### Compiler-warning closure

| Previous warning | Current implementation | Result |
|---|---|---|
| Unused `childA` | `NetdNoticeRecoveryAndFeedbackTests.swift:123` uses `XCTAssertNotNil`. | CLOSED |
| Mutable `publishedSocketFD` capture | `:164–165` captures an immutable descriptor after successful creation. | CLOSED |
| Mutable `sockB` capture | `NetdNoticeRestartAndFeedbackTests.swift:175–176` captures an immutable descriptor after successful creation. | CLOSED |

Descriptor cleanup remains registered. The affected tests retain their original behavioral assertions.

### R1–R6 production invariants

| Invariant | Result | Source evidence |
|---|---|---|
| Positive managed job identity and PID-reuse protection | PASS | `DaemonLaunchAgentController.swift:83–153` |
| Missing sockets cannot independently authorize destructive restart | PASS | `MeshDaemonController+NetdNotices.swift:64–90,130–153` |
| Changed or indeterminate managed identity refuses restart | PASS | `MeshDaemonController+NetdNotices.swift:89–90,130–138` |
| Confirmed stopped job starts non-destructively | PASS | `MeshDaemonController+NetdNotices.swift:145–160` |
| Child confirmation binds epoch and handle identity | PASS | `MeshDaemonController+NetdNotices.swift:95–100,162–187` |
| Responsive restart atomically validates sessions | PASS | `MeshDaemonController+NetdNotices.swift:228–243`, `mesh/netd/daemon_restart.go:132–145` |
| Exit-113 recovery bounded per operation | PASS | `DaemonLaunchAgentController.swift:321–388` |
| Protective probe and final retry omit `-k` | PASS | `DaemonLaunchAgentController.swift:352,382` |
| Approval and cancellation revalidation | PASS | `DaemonLaunchAgentController.swift:295–315,329–385` |
| Child restart reselects authoritative run mode | PASS | `MeshDaemonController+NetdNotices.swift:172–187` |
| Socket baseline captured before suspended probe | PASS | `MeshDaemonController+NetdLifecycle.swift:314–328,347–374` |
| Cached local-netd upgrade renegotiation | PASS | `MeshDaemonController+NetdLifecycle.swift:97–109` |
| Failed initial bootstrap remains retryable | PASS | `MeshDaemonController.swift:327–331,382–403` |
| Non-silent coalesced ensure preserves failure | PASS | `MeshDaemonController+DaemonProcess.swift:13–45`, `MeshDaemonController+NetdLifecycle.swift:69–90` |
| Operation banners and lifecycle feedback remain independent | PASS | `MeshDaemonController+NetdNotices.swift:17–37` |
| Duplicate-bundle guidance and refusal lifetime | PASS | `MeshDaemonController+NetdLifecycle.swift:143–164`, `MeshDaemonController+NetdNotices.swift:195–243` |
| Cancellation during suspended 2FA ensure | PASS | `MeshDaemonController+Authentication.swift:73–79,201–209` |
| Direct and MAS error provenance | PASS | `MeshIPCClient.swift:12–18,227–243`, `InProcessMeshIPCClient.swift:232–271` |
| Semantic localization and confirmation ownership | PASS | `NetdNotice.swift:59–104,204–246,255–314` |
| Bounded accessibility synchronization | PASS | `NetdNoticeVisibilityUITests.swift:449–465` |
| Track-specific coalesced diagnostic assertions | PASS | `NetdNoticeAuthLifecycleTests.swift:103–111` |

The tracked source diff fingerprint is identical to Round 6. The Round 7 source changes are confined to the untracked test set.

### Apple HIG five-lens re-audit

**Overall rating — Good. Critical: 0 | High: 0**

| Lens | Critical | High | Assessment |
|---|---:|---:|---|
| Accessibility | 0 | 0 | Text and symbols convey severity. Decorative symbols are accessibility-hidden. Narrow-width tests verify button geometry and containment. |
| Platform conventions | 0 | 0 | Native confirmation dialogs, explicit Cancel, conditional destructive roles and consistent sheet widths. |
| Visual design and craft | 0 | 0 | Semantic colors, wrapping messages and conditional zero-footprint Workbench presentation. |
| Interaction and feedback | 0 | 0 | All four surfaces share `NetdNoticeCallout`. Recovery actions reach their respective owners. |
| Content and writing | 0 | 0 | Localized diagnostics and confirmation copy distinguish starting from destructive restarting. |

Relevant local guidance includes `accessibility.md › Vision`, `layout.md › Adaptability`, `alerts.md › Buttons`, `feedback.md › Best practices`, and `writing.md › Best practices`.

Rendered contrast, VoiceOver traversal, keyboard focus and actual enlarged-text geometry remain pending GUI verification.

### Engineering hygiene

| Check | Result |
|---|---|
| Scoped `git diff --check` | PASS |
| Tracked changes | 39 files, +2,531 / −506 |
| Untracked Swift sources | Five files, 1,954 lines |
| Untracked whitespace and conflict markers | PASS |
| Legacy combined-banner API | Removed |
| Boolean LaunchAgent wrappers and redundant string diagnostics | Removed |
| Single mock operation history | PASS |
| Modified lock and callback discipline | PASS |
| Added test sleeps or `Task.yield()` | Zero |
| Localization catalog | 2,643 keys, 39 new bilingual entries, zero existing entries changed |
| MAS conditional compilation | PASS |
| System network configuration mutations | None introduced |

All five new files satisfy the 500-line ceiling.

| File | Verified lines | Result |
|---|---:|---|
| `NetdNoticeTestSupport.swift` | 493 | PASS |
| `NetdNoticeAuthLifecycleTests.swift` | 494 | PASS |
| `NetdNoticeVisibilityUITests.swift` | 482 | PASS |
| `NetdNoticeRecoveryAndFeedbackTests.swift` | 265 | PASS |
| `NetdNoticeRestartAndFeedbackTests.swift` | 220 | PASS |

The previously disclosed best-effort scratch cleanup remains at `NetdNoticeAuthLifecycleTests.swift:483`. Existing best-effort peer refresh also remains. Neither represents a new regression.

## 3. Fresh Headless Evidence & Consistency Verification

### Source fingerprint verification

**[Recorded summary](.build/test-all/20261226-120100-98275/summary.txt) — NON-STALE, EXACT SOURCE MATCH**

I regenerated the current source snapshot using the repository's read-only `test_all_report.py snapshot` command and compared it byte-for-byte with both recorded snapshots.

| Check | Result |
|---|---|
| HEAD | `5f6962a83684b5291e85c2640d673dd02b9669a1` |
| Recorded start versus end | Identical |
| Current source versus recorded start | Identical |
| Current source versus recorded end | Identical |
| Source status entries | 43 |
| Untracked source files | 5 |
| Staged changes | None |
| Ignored `Config/Local.xcconfig` | Absent |

Verified SHA-256 fingerprints:

```text
Source status
df908dd0619be66ef5db4742b4a35876d141af3b3c2b80bb19325b0d32a6ac69

Unstaged source diff
a14ef8d366bac1c7d1925fc6db2a8a5e56e6afb76470b2989471b9c99f5065cd

Untracked source contents
eeaa4efb2e8123ff25251339c4659a3efc75f8fb64dd89ecf83ac57fd31614e8
```

The comparison covers the gate's defined source scope, which excludes documentation and Markdown files.

### Recorded headless results

I cross-checked the summary against `meta.txt`, `steps.tsv`, underlying logs and parsed test-result records.

| Check | Verified result |
|---|---|
| Apple standards | PASS, 31 advisory warnings |
| English localization | PASS, 0/2,643 missing |
| Data isolation | PASS |
| Unwired hooks | PASS, 151 scanned / 139 wired / 12 allowlisted |
| Go file-size gate | PASS |
| SSHMonKit | 1,256 passed / 0 failed / 2 skipped |
| SwiftTerm | 312 passed / 0 failed / 7 skipped |
| Direct hello package regression | PASS, `logs/swift-sshmonkit.log:247–248` |
| Required SSHMonKit real-netd integration | PASS, `logs/swift-sshmonkit.log:1137–1138` |
| Selected required tests | PASS |
| macOS App tests | DESELECTED |
| Overall verdict | **PARTIAL, exit 0** |

### Build-for-testing evidence

I inspected both latest Xcode build manifests and their compressed activity logs, including the selected build-track flags and compiler diagnostics.

| Track | Recorded build | Errors | Total warnings | `NetdNotice*` warnings |
|---|---|---:|---:|---:|
| Direct — `SSHMON_MAS_BUILD=NO` | PASS | 0 | 1 | **0** |
| MAS — `SSHMON_MAS_BUILD=YES` | PASS | 0 | 1 | **0** |

The only compiler warning recorded in each latest build is outside this card's changes.

`MacColdRestoreAndLifecycleTests.swift:345:27` — `autoConfirmAlerts` mutated after capture by a sendable closure.

The previous Direct activity log contains all three reported notice-test warnings. The latest Direct activity log recompiles all five notice-test sources and contains none of them.

**`ZERO_NETD_NOTICE_WARNINGS` independently confirmed.**

## 4. Final disposition

**APPROVE — P0: 0 | P1: 0 | P2: 0**

Round 7 closes the remaining review finding. No further corrective implementation is requested.

This approval covers the code review and available headless evidence. Full Direct/MAS acceptance and execution of the new macOS application tests remain pending until `HandsOnSignedD` testing is paused.

Keep `BACKLOG.md:201,299` open until those acceptance gates pass. The separate duplicate-bundle registration issue at `BACKLOG.md:300` remains appropriately documented, along with the previously acknowledged limitation between observing launchd job identity and issuing a label-based kickstart.