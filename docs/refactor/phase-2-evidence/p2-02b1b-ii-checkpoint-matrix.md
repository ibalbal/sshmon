# P2-02b-1b-ii Deterministic & Integration Acceptance Matrix

## A. Format & Single-Parse-Point Snapshot (7 / 7)

| Card Requirement | Test Method | Test Suite |
|---|---|---|
| v2 full-field round trip incl. `streamOffset > Int64.max` | `testCheckpointV2RoundTripPreservesIdentityAndUInt64Offset` | `TerminalCheckpointStoreTests` |
| v1 and unknown future versions (v3) discarded & deleted | `testV1AndUnknownVersionsAreDiscarded` | `TerminalCheckpointStoreTests` |
| Corrupt magic/length/UUID/empty-state/unmanaged-gen rejected | `testCorruptEnvelopeCannotSupplyRestoreIdentity` | `TerminalCheckpointStoreTests` |
| Mid-batch slice boundary matches exact consumed offset & screen | `testCheckpointCapturesOneParsedSliceBoundary` | `TerminalCheckpointDriverTests` |
| Parser-side title, workingDirectory, size captured before MainActor publish | `testCheckpointUsesParserMetadataBeforeMainPublication` | `TerminalCheckpointDriverTests` |
| Full terminal state round trip (normal/alt/scrollback/viewport/cursor/modes/colors/OSC 8) | `testCheckpointRoundTripPreservesTerminalState` | `TerminalCheckpointDriverTests` |
| Serialization failure preserves previous file & `lastSavedAt`, reports `.encoding`, continues parsing | `testCheckpointEncodingFailureKeepsLastValidFile` | `TerminalCheckpointDriverTests` |

## B. Cold Restore, Side-Effect Isolation & `.historyOnly` (17 / 17)

| Card / §13.9 Requirement | Test Method | Test Suite |
|---|---|---|
| `.restored` & screen published on MainActor BEFORE `transport.start` | `testRestorePublishesScreenBeforeTransportStart` | `TerminalColdRestoreTests` |
| Cold restore requests exact PTY ID, offset, `.observe`, `nil` lease | `testColdRestoreRequestsObserveWithoutLease` | `TerminalColdRestoreTests` |
| No checkpoint honors explicit `.new` and `.restore` opening intent | `testNoCheckpointHonorsExplicitOpeningIntent` | `TerminalColdRestoreTests` |
| Valid unmanaged checkpoint restores screen, enters `.ended`, zero `start` | `testValidUnmanagedCheckpointNeverStartsTransport` | `TerminalColdRestoreTests` |
| Corrupt opaque state deletes corrupt file (preserving newer concurrent save) & restores same PTY from 0 | `testCorruptOpaqueStateRestoresSamePTYFromZero` | `TerminalColdRestoreTests` |
| Corrupt unmanaged checkpoint deletes bad file & honors `opening` | `testCorruptUnmanagedCheckpointUsesOpeningIntent` | `TerminalColdRestoreTests` |
| `sessionNotFound` keeps restored screen, enters `.ended`, zero new shell | `testMissingHostedSessionEndsWithoutNewShell` | `TerminalColdRestoreTests` |
| Repeated `start()` and cancel during restore never launch transport twice or late | `testRepeatedStartAndCancelledRestoreDoNotOpenTwice` | `TerminalColdRestoreTests` |
| Partial UTF-8, CSI, OSC, DCS, APC continuation preserved across save/reload/restore | `testRestorePreservesPartialParserContinuation` | `TerminalColdRestoreTests` |
| Restored DEC 2026 expires without further output & on immediate `.ended` | `testRestoredDEC2026ExpiresWithoutFurtherOutput` | `TerminalColdRestoreTests` |
| Restored title & workingDirectory survive ordinary unrelated live output | `testRestoredPluginMetadataSurvivesUnrelatedOutput` | `TerminalColdRestoreTests` |
| Zero external side effects (DA/DSR, OSC 52, OSC 9/777, BEL, resize) across restore/replay/synthetic/probes | `testRestoreDoesNotEmitExternalSideEffects` | `TerminalColdRestoreTests` |
| Restored hint baseline suppresses old hints, allows live completion & re-appearance | `testRestoredHintBaselineAllowsOnlyNewLiveHints` | `TerminalColdRestoreTests` |
| Rejects foreign account, hostNodeID, sessionID, PTY, nil/unverified/guest/revoked before display | `testRejectsForeignAccountHostSessionAndPTYBeforeDisplay` | `TerminalColdRestoreAuthorizationTests` |
| `.doNotPersist(.sensitive)` validates & restores existing checkpoint while blocking writes | `testDoNotPersistStillValidatesExistingCheckpoint` | `TerminalColdRestoreAuthorizationTests` |
| §13.9.2 `.historyOnly` restores verified checkpoint without transport, allows scroll/select/search/local resize, blocks input/remote resize | `testHistoryOnlyRestoresVerifiedCheckpointWithoutStartingTransportAndAllowsLocalInspection` | `TerminalColdRestoreAuthorizationTests` |
| §13.9.2 `.historyOnly` rejects missing/corrupt/foreign checkpoint with explicit failure, zero `.new` | `testHistoryOnlyRejectsMissingCorruptOrForeignCheckpointWithoutOpeningNew` | `TerminalColdRestoreAuthorizationTests` |

## C. Offset, Generation & Gaps (10 / 10)

| Card Requirement | Test Method | Test Suite |
|---|---|---|
| `streamGap` immediately advances checkpoint offset to `resumeAt` without real output | `testGapAdvancesCheckpointOffsetWithoutRealOutput` | `TerminalCheckpointDriverTests` |
| Checkpoint saved immediately after `streamGap` restores cleanly with valid parser state | `testCheckpointImmediatelyAfterGapCanRestoreAgain` | `TerminalCheckpointDriverTests` |
| Multi-slice / cross-segment `.synthetic` recovery changes neither offset nor output generation, and mid-synthetic checkpoint restores cleanly in `.ground` for subsequent real output | `testSyntheticRecoveryChangesNeitherOffsetNorGeneration`, `testB9MidSyntheticRecoveryCheckpointRestoresCleanlyForSubsequentRealOutput` | `TerminalCheckpointDriverTests`, `TerminalCheckpointReworkGroupCTests` |
| `.replayEnded` barrier does not repair or mutate `parsedOffset` | `testReplayEndedDoesNotRepairParsedOffset` | `TerminalCheckpointDriverTests` |
| Historical replay lower than writable generation saves true producing generation | `testCheckpointTracksProducingGenerationAcrossReplay` | `TerminalCheckpointDriverTests` |
| Same-PTY `shellReplaced` without new real output keeps previous output generation on disk; zero-byte segments do not create generation | `testShellReplacementWithoutOutputKeepsCheckpointGeneration` | `TerminalCheckpointDriverTests` |
| `replacedSession` / new PTY resets identity, offset, and `parsedShellGeneration = nil` | `testReplacedSessionDropsPreviousPTYBaseline` | `TerminalCheckpointDriverTests` |
| Known generation mismatch produces one notice; `nil` generation does not falsely alert | `testColdGenerationMismatchProducesOneNotice` | `TerminalCheckpointDriverTests` |
| Late save from replaced PTY identity cannot overwrite new PTY checkpoint | `testOldPTYSaveCannotOverwriteReplacedSession` | `TerminalCheckpointDriverTests` |
| Two consecutive disk cold restores preserve exact output without duplicates or skips | `testTwoConsecutiveColdRestoresPreserveExactOutput` | `TerminalCheckpointDriverTests` |

## D. Policy, Hosting Matrix, Persistent Status & Scheduling (7 / 7)

| Card / §13.8 / §13.9 Requirement | Test Method | Test Suite |
|---|---|---|
| Full policy × accessScope × `TerminalHosting` matrix (owner observer, guest controller, nil scope, `.inProcess` nil PTY/gen, `.unknown` disabled, `.peerDaemon` node match/mismatch, `.routeChanged` invariant) | `testCheckpointPolicyAndAccessScopeMatrix` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Scope downgrade `owner -> guest/nil -> owner` permanently invalidates pending save from old epoch | `testScopeDowngradeInvalidatesPendingSave` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Monotonic 2 s quiet, 30 s continuous non-starvation, and simultaneous coalescing | `testQuietAndContinuousCheckpointDeadlines` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Clean/idle session does not repeat periodic saves | `testIdleCheckpointDoesNotRepeatWithoutChanges` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Output arriving during in-flight save remains dirty for next deadline | `testOutputDuringSaveRemainsDirty` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Explicit `saveCheckpoint()` awaits actual commit & MainActor `state.checkpoint` settlement; repeated failure deduplication | `testExplicitSaveAwaitsItsOwnCommit` | `TerminalCheckpointPolicyAndSchedulingTests` |
| Wall-clock jumps (`dateProvider`) do not shift monotonic deadlines | `testWallClockChangesDoNotShiftCheckpointDeadlines` | `TerminalCheckpointPolicyAndSchedulingTests` |

## E. Lifecycle & `TerminalForgetOutcome` (11 / 11)

| Card / §13.8.2 Requirement | Test Method | Test Suite |
|---|---|---|
| `detach()` drains tail output + input disposal + `.ended` + commits final checkpoint before return | `testDetachDrainsThenCommitsFinalCheckpoint` | `TerminalCheckpointLifecycleTests` |
| Concurrent `detach()` calls coalesce and all await one final save | `testConcurrentDetachAwaitsOneFinalSave` | `TerminalCheckpointLifecycleTests` |
| `close()` and natural exit retain checkpoint until `forget(terminating: false)` | `testCloseAndNaturalExitRetainCheckpointUntilForget` | `TerminalCheckpointLifecycleTests` |
| `forget(terminating: false)` revokes persistence, deletes checkpoint, detaches without `close()`, zero resurrection | `testForgetWithoutTerminationDetachesAndPreventsResurrection` | `TerminalCheckpointLifecycleTests` |
| `forget(terminating: true)` deletes only on `.confirmedHostExit` (exitCode 0 and non-zero 130) | `testForgetTerminatingDeletesOnlyOnConfirmedExit` | `TerminalCheckpointLifecycleTests` |
| Close denial returns `.denied(reason:)`, keeps attachment & checkpoint, allows subsequent saves | `testCloseDenialKeepsAttachmentAndCheckpoint` | `TerminalCheckpointLifecycleTests` |
| Unconfirmed endings (EOF, timeout, disconnect, `nil/nil`, error+exitCode, `sessionNotFound`) return `.terminationUnconfirmed` and keep checkpoint | `testUnconfirmedEndedNeverDeletesCheckpoint` | `TerminalCheckpointLifecycleTests` |
| `.controlDenied(kind: .write)` does not settle pending `forget(terminating: true)` | `testWriteDenialDoesNotSettleForget` | `TerminalCheckpointLifecycleTests` |
| Overlapping `close()`/`forget(true)` uses immutable `closeInternal()` outcome | `testForgetUsesImmutableCloseOutcomeAcrossConcurrentRequests` | `TerminalCheckpointLifecycleTests` |
| §13.8.2 `removalFailed(hostExitConfirmed:)` returned on unlink error; retry after confirmed exit returns `.forgotten` without resending `close()` | `testForgetRemovalFailureReturnsOutcomeAndRetryDoesNotResendClose` | `TerminalCheckpointLifecycleTests` |
| §13.8.2 / §13.9.2 `.historyOnly` `forget(true)` does not close host and keeps checkpoint; `forget(false)` deletes | `testHistoryOnlyForgetTerminatingDoesNotCloseHostAndKeepsCheckpoint` | `TerminalCheckpointLifecycleTests` |

## F. Store Capacity, Security & Concurrency Races (16 / 16)

| Card Requirement | Test Method | Test Suite |
|---|---|---|
| List & idempotent removal ignore unrelated files | `testListAndIdempotentRemovalIgnoreUnrelatedFiles` | `TerminalCheckpointStoreTests` |
| Capacity evicts oldest successful write, not oldest read (persists across Store recreation) | `testCapacityEvictsOldestWriteNotOldestRead` | `TerminalCheckpointStoreTests` |
| Same-UUID replacement charges net growth including outer metadata | `testReplacementChargesOnlyNetGrowth` | `TerminalCheckpointStoreTests` |
| `setDisplayed` protects until released; explicit `remove`/`removeAll` bypasses protection | `testDisplayedSessionsAreProtectedUntilReleased` | `TerminalCheckpointStoreTests` |
| Protected capacity exhaustion throws `capacityExceeded`, preserving old bytes | `testProtectedCapacityFailurePreservesPreviousBytes` | `TerminalCheckpointStoreTests` |
| Impossible eviction plan never pre-deletes candidates | `testImpossibleEvictionPlanDoesNotDeleteCandidates` | `TerminalCheckpointStoreTests` |
| Dir `0700`, file `0600`, backup exclusion, iOS `.completeUntilFirstUserAuthentication` | `testCheckpointFileProtectionAndBackupExclusion` | `TerminalCheckpointStoreTests` |
| Init cleans only orphaned `.<UUID>.tmp`, preserving `other.tmp`, `.hidden.tmp`, subdirs, active staging | `testInitializationRemovesOnlyOwnedStagingFiles` | `TerminalCheckpointStoreConcurrencyTests` |
| Short write and injected rename failure preserve previous checkpoint & clean staging | `testPartialWriteAndRenameFailurePreservePreviousCheckpoint` | `TerminalCheckpointStoreConcurrencyTests` |
| Out-of-order older save cannot overwrite newer committed snapshot | `testOlderSaveCannotOverwriteNewerCommit` | `TerminalCheckpointStoreConcurrencyTests` |
| `remove` invalidates save queued before Store entry | `testRemoveInvalidatesSaveQueuedBeforeStoreEntry` | `TerminalCheckpointStoreConcurrencyTests` |
| `removeAll` invalidates in-flight writes for only that account | `testRemoveAllInvalidatesInFlightWritesForOnlyThatAccount` | `TerminalCheckpointStoreConcurrencyTests` |
| `removeAll` invalidates queued saves even when account has zero files on disk | `testRemoveAllInvalidatesAccountWithoutExistingFiles` | `TerminalCheckpointStoreConcurrencyTests` |
| `removeCheckingFailure` reports false on FS error, true on success/`ENOENT` | `testRemoveCheckingFailureReturnsFalseOnErrorAndTrueOnSuccessOrMissing` | `TerminalCheckpointStoreConcurrencyTests` |
| `removeIfMatching` deletes corrupt target while preserving concurrently written newer checkpoint | `testRemoveIfMatchingDeletesCorruptOriginalAndPreservesNewerReplacement` | `TerminalCheckpointStoreConcurrencyTests` |
| Shared directory coordinator across distinct Store instances and path aliases | `testSharedCoordinatorAcrossDistinctStoreInstancesAndPathAliases` | `TerminalCheckpointStoreConcurrencyTests` |

## R1–R3. Real `sshmon-netd` Hosted PTY Integration (3 / 3)

| Card §11 Scenario | Test Method | Test Suite |
|---|---|---|
| R1: Two consecutive disk cold restores with genuine offline replay & same host PID | `testRealNetdTwoColdRestoresKeepSameHostedPTY` | `TerminalCheckpointNetdIntegrationTests` |
| R2: Detached output exceeding 1 MiB replay ring -> `replayFrom > streamOffset`, `streamGap`, clean re-restore | `testRealNetdDetachedReplayGapResumesAtAdvertisedOffset` | `TerminalCheckpointNetdIntegrationTests` |
| R3: Online observer `overflow_reset` (`streamGap` + non-zero `.synthetic`, verified `parked=true` & `L2_CAPACITY_WAIT`, `synthetic_offset=3201841->3201841`) -> save -> `SIGKILL` standalone `TerminalCheckpointClient` (archived TSan child stderr = 0 warnings) -> fresh client cold restore | `testRealNetdObserverOverflowCrashAndColdRestore` | `TerminalCheckpointNetdIntegrationTests` |

## Rework 1 (B1–B9) Deterministic Regression Suite (13 / 13)

| Review Blocker | RED Failure Log | Test Method | Test Suite |
|---|---|---|---|
| **B1** Ownership-checked removal on `forget(false)` (wrong account, wrong host, nil/unverified/guest, wrong explicit PTY, reclaimed UUID by new account) | `p2-02b1b-ii-r1-red-group-a.log` | `testB1ForgetAfterFailedOrForeignOwnershipNeverDeletesOtherAccountsCheckpoint` | `TerminalCheckpointReworkGroupATests` |
| **B2** Account logout (`removeAll`) revokes armed periodic timer, explicit save, re-attach, and final detach save without affecting other accounts | `p2-02b1b-ii-r1-red-group-a.log` | `testB2AccountLogoutPreventsPeriodicExplicitReattachAndDetachResurrection` | `TerminalCheckpointReworkGroupATests` |
| **B3** Core `deinit` during in-flight periodic save (`beforeCommit`) prevents late disk write | `p2-02b1b-ii-r1-red-group-a.log` | `testB3DeinitDuringInFlightPeriodicSavePreventsCommit` | `TerminalCheckpointReworkGroupATests` |
| **B3** Permission downgrade (`owner -> guest -> owner`) & PTY replacement strictly serialize with `finalizeCommit` critical section | `p2-02b1b-ii-r1-red-group-a.log` | `testB3DowngradeAndPTYReplacementSerializeWithFinalizeCommitCriticalSection` | `TerminalCheckpointReworkGroupATests` |
| **B8** Eviction `EACCES` rolls back destination & reports failure (both new & replacement); recreated Store converges over-capacity directory | `p2-02b1b-ii-r1-red-group-a.log` | `testB8EvictionFailureDoesNotReportCommittedAndRecreatedStoreConvergesOverCapacity` | `TerminalCheckpointReworkGroupATests` |
| **B4** Revocation between parser restore completion and MainActor apply never flashes `.restored`, title, workingDirectory, or screen | `p2-02b1b-ii-r1-red-group-b.log` (+ deterministic `beforePublishRestore` barrier) | `testB4RevocationBetweenParserRestoreAndMainApplyNeverPublishesRestoredOrLeaksMetadata` | `TerminalCheckpointReworkGroupBTests` |
| **B4** Revocation during corrupt checkpoint `removeIfMatching` blocks `.restore(0)` / `.new` fallback transport launch | `p2-02b1b-ii-r1-red-group-b.log` | `testB4RevocationDuringCorruptCheckpointCleanupBlocksFallbackTransportLaunch` | `TerminalCheckpointReworkGroupBTests` |
| **B5** Pre-start `.historyOnly` & pending-restore Core block `send`, `paste`, and remote `transport.resize` | `p2-02b1b-ii-r1-red-group-b.log` | `testB5PreStartHistoryOnlyAndPendingRestoreBlockInputPasteAndRemoteResize` | `TerminalCheckpointReworkGroupBTests` |
| **B5** Dropping last Core reference while restore is blocked on `parserQueue` deallocates immediately and never starts transport late | `p2-02b1b-ii-r1-red-group-b.log` | `testB5DeallocatingCoreDuringBlockedRestoreCancelsWithoutStartingTransport` | `TerminalCheckpointReworkGroupBTests` |
| **B7** Natural confirmed exit + `forget(false)` unlink failure preserves `hostExitConfirmed == true`; post-ended revocation clears `.io` failure & publishes `.disabled`; unknown-host `.historyOnly` close preserves checkpoint until explicit `forget(false)` | `p2-02b1b-ii-r1-red-group-b.log` | `testB7NaturalExitAndFailureStateRemovalFailurePreserveHostExitAndPublishDisabled` | `TerminalCheckpointReworkGroupBTests` |
| **B6** Old commit succeeding after newer encoding failure updates `lastSavedAt` while preserving `.encoding` failure; old failure after newer commit keeps newer status | `p2-02b1b-ii-r1-red-group-c.log` | `testB6OldSuccessAfterNewFailureUpdatesLastSavedAtWhileKeepingNewerFailure` | `TerminalCheckpointReworkGroupCTests` |
| **B6** Post-commit guest downgrade settlement reflects committed disk timestamp; post-forget settlement never resurrects `lastSavedAt` | `p2-02b1b-ii-r1-red-group-c.log` (+ deterministic `afterCommitBeforeSettle` barrier) | `testB6PostCommitDowngradeRevocationStillReflectsCommittedDiskTimestamp` | `TerminalCheckpointReworkGroupCTests` |
| **B9** Mid-synthetic real `OverflowRecoverySequence` CSI split checkpoint keeps live continuation intact and cold-restores in `.ground` for subsequent real text/offset/generation | `p2-02b1b-ii-r1-red-group-c.log` | `testB9MidSyntheticRecoveryCheckpointRestoresCleanlyForSubsequentRealOutput` | `TerminalCheckpointReworkGroupCTests` |


## Closure 1 (P0-1..P1-4, NB#2, NB#4) Deterministic Regression Suite (12 / 12)

| Closure Item | RED Failure Log | Test Method | Test Suite |
|---|---|---|---|
| **P0-1** Pre-start wrong explicit PTY (`restoring: cpA` & `restoring: nil`) `forget(false)` preserves disk checkpoint & tickets | `p2-02b1b-ii-c1-red-group-a.log` | `testP01PreStartWrongExplicitPTYForgetDoesNotDeleteDiskCheckpoint` | `TerminalCheckpointClosureGroupATests` |
| **P0-1** Expired Core created before `remove(sessionID:)` cannot delete recreated same-account/host checkpoint | `p2-02b1b-ii-c1-red-group-a.log` | `testP01ExpiredCoreAfterRemoveAndRecreateDoesNotDeleteNewCheckpoint` | `TerminalCheckpointClosureGroupATests` |
| **P0-2** Public `store.save(_:)` paused in `beforeCommit` throws `.staleWrite` after same-owner `forget(false)` without affecting other accounts | `p2-02b1b-ii-c1-red-group-a.log` | `testP02PublicStoreSavePausedBeforeCommitCannotResurrectAfterForget` | `TerminalCheckpointClosureGroupATests` |
| **P1-1** Unreadable checkpoint (`chmod 000` / empty catalog) returns `.removalFailed(hostExitConfirmed: false)` and succeeds on retry after restoring read access | `p2-02b1b-ii-c1-red-group-a.log` | `testP11UnreadableCheckpointOwnershipReturnsRemovalFailedAndSucceedsOnRetry` | `TerminalCheckpointClosureGroupATests` |
| **P0-3 (Part 2)** No-checkpoint explicit `.restore(...)` revoked before `start()` ends `.policyDenied` with zero `transport.start` | `p2-02b1b-ii-c1-red-group-b.log` | `testP03NoCheckpointExplicitRestoreRevokedBeforeStartNeverLaunchesTransport` | `TerminalCheckpointClosureGroupBTests` |
| **P0-3 (Part 2)** Queued Reader paused at `beforeTransportStart` revoked across normal restore, corrupt PTY fallback, corrupt `.new` fallback, and explicit `.restore` | `p2-02b1b-ii-c1-red-group-b.log` + deterministic `beforeTransportStart` hook | `testP03ReaderQueuedBeforeTransportStartRevocationBlocksStartAcrossRestoreBranches` | `TerminalCheckpointClosureGroupBTests` |
| **P1-4** Concurrent `Core.init` and `removeAll(accountID:)` never lose pre-start revocation and pass TSan with 0 races | `p2-02b1b-ii-c1-red-group-b.log` | `testP14ConcurrentCoreInitAndAccountLogoutNeverLosesRevocationOrRaces` | `TerminalCheckpointClosureGroupBTests` |
| **NB#4** Concurrent explicit `saveCheckpoint()` on unchanged `(dirtySequence, epoch)` coalesces into one commit | `p2-02b1b-ii-c1-red-group-b.log` | `testNB4ConcurrentExplicitSavesOnUnchangedStateCoalesceIntoSingleCommit` | `TerminalCheckpointClosureGroupBTests` |
| **P1-2** Second-victim eviction `EACCES` restores first victim & preserves all existing files byte-for-byte | `p2-02b1b-ii-c1-red-group-c.log` | `testP12SecondVictimEvictionFailurePreservesFirstVictimAndAllExistingFiles` | `TerminalCheckpointClosureGroupCTests` |
| **P1-2** Concurrent `load`/`all` readers block on commit lock and never observe uncommitted/rolled-back checkpoint | `p2-02b1b-ii-c1-red-group-c.log` | `testP12ConcurrentReaderCannotObserveUncommittedCheckpointBeforeEvictionRollback` | `TerminalCheckpointClosureGroupCTests` |
| **P1-2** Interrupted mid-commit orphan `.commit-bak.*` / `.evict-bak.*` and over-capacity files converge on Store restart | `p2-02b1b-ii-c1-red-group-c.log` | `testP12InterruptedMidCommitOrphanBackupsAndOverCapacityConvergeOnRestart` | `TerminalCheckpointClosureGroupCTests` |
| **P1-3** Concurrent first Store initialization on same directory cannot commit against an empty catalog before initial scan completes | `p2-02b1b-ii-c1-red-group-c.log` | `testP13ConcurrentFirstStoreInitCannotCommitBeforeInitialScanCompletes` | `TerminalCheckpointClosureGroupCTests` |
