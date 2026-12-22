import Foundation
import SSHMonCore
import SwiftTerm

// MARK: - Verification Assertions (06C-C Plan §4.1 + 2 Prototype Defect Fixes)

@MainActor
enum P206CCVerificationRunner {
    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw P206CCFailure(message) }
    }

    static func runAllChecks() async throws {
        try await testRecoveryGroupingDeduplicationAndCapabilities()
        try await testLifecycleDialogsNonDestructiveForgetAndArchiveSeparation()
        try await testAsyncSearchSummaryAndSnapshotLoading()
        try await testOfflinePreservationObserverFlowAndMotionTokens()
        try await testUnconfirmedExitAndHistoryOnlyNeverDeleteRecordOnClose()
        try await testOfflineUnopenedRowReadOnlyEntryDedupAndHistoryOnlyForget()
        try await testParityTabRenameQuotaBadgeReconnectAndStreamDenial()
        try await P206CCRework1Tests.runAll()
    }

    /// 06C-C §4.1 #1: Two groups, identity deduplication, `.inProcess` history-only, share-guest gating.
    private static func testRecoveryGroupingDeduplicationAndCapabilities() async throws {
        let openID = UUID()
        let directHistoryID = UUID()
        let dupHistoryID = UUID()
        let lanRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())

        let activeOpen = MobileTerminalActiveEntry(
            id: "peer-mac|pty-100", openSessionID: openID, checkpointSessionID: dupHistoryID,
            hostNodeID: "peer-mac", ptySessionID: "pty-100", title: "prod-db",
            terminalTitle: "psql · main", subtitle: "Mac Studio",
            hosting: .peerDaemon(nodeID: "peer-mac"), routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected))),
            controlRole: .controller, canWrite: true, isShareGuest: false, shareExpiresAt: nil,
            isPeerOffline: false, startedAt: Date().addingTimeInterval(-3600), activity: .runningCommand
        )
        let dupRemote = MobileTerminalActiveEntry(
            id: "remote-dup|pty-100", openSessionID: nil, checkpointSessionID: nil,
            hostNodeID: "peer-mac", ptySessionID: "pty-100", title: "prod-db",
            terminalTitle: nil, subtitle: "Mac Studio",
            hosting: .peerDaemon(nodeID: "peer-mac"), routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected))),
            controlRole: .observer, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
            isPeerOffline: false, startedAt: Date(), activity: .idlePrompt
        )
        let shareGuest = MobileTerminalActiveEntry(
            id: "peer-mac|pty-guest", openSessionID: nil, checkpointSessionID: nil,
            hostNodeID: "peer-mac", ptySessionID: "pty-guest", title: "guest-review",
            terminalTitle: nil, subtitle: "Mac Studio",
            hosting: .peerDaemon(nodeID: "peer-mac"), routeSource: .session(nil),
            controlRole: nil, canWrite: false, isShareGuest: true,
            shareExpiresAt: Date().addingTimeInterval(1800), isPeerOffline: false,
            startedAt: Date(), activity: .idlePrompt
        )
        let dupHistory = MobileTerminalHistoryEntry(
            id: dupHistoryID, hostNodeID: "peer-mac", ptySessionID: "pty-100",
            title: "prod-db", subtitle: "Mac Studio", savedAt: Date(),
            hosting: .peerDaemon(nodeID: "peer-mac"), isHostExitConfirmed: false, canReconnectAsNew: false
        )
        let directHistory = MobileTerminalHistoryEntry(
            id: directHistoryID, hostNodeID: "self-ios", ptySessionID: nil,
            title: "staging-ssh", subtitle: "deploy@198.51.100.10:22", savedAt: Date().addingTimeInterval(-7200),
            hosting: .inProcess, isHostExitConfirmed: false, canReconnectAsNew: true
        )

        let raw = MobileTerminalRecoverySnapshot(
            activeEntries: [activeOpen, dupRemote, shareGuest],
            historyEntries: [dupHistory, directHistory],
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: [], lastErrorMessage: nil
        )
        let normalized = TerminalRecoveryGrouping.deduplicated(raw)
        try expect(normalized.activeEntries.count == 2, "Duplicate (hostNodeID, ptySessionID) must collapse to one active row")
        try expect(normalized.activeEntries.first?.openSessionID == openID, "Deduplication must prefer the open live session entry")
        try expect(normalized.historyEntries.map(\.id) == [directHistoryID], "History group must exclude (hostNodeID, ptySessionID) already in active group")

        let guestCaps = TerminalRecoveryRowCapabilities.resolve(for: shareGuest)
        try expect(!guestCaps.canAttachOrFocus && !guestCaps.canViewLastScreen && guestCaps.canRevokeShare && !guestCaps.canForgetHistoryOnly && !guestCaps.canForgetRunning,
                   "Share guest row must hide attach/preview/forget and expose only revokeShare")

        let directCaps = TerminalRecoveryRowCapabilities.resolve(for: directHistory)
        try expect(!directCaps.canAttachOrFocus && directCaps.canViewLastScreen && directCaps.canReconnectAsNew && directCaps.canForgetHistory,
                   "Direct .inProcess history entry must open history-only and allow forget + reconnect-as-new")

        var histState = TerminalSessionState()
        histState.isHistoryOnly = true
        histState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))
        let histDriver = P206CCFakeSessionDriver(title: "staging-ssh", hosting: .inProcess, ptySessionID: nil, state: histState)
        let header = TerminalSessionHeaderPresentation.make(from: histDriver)
        try expect(header.primaryAction == .reconnectAsNew, "History-only session must expose reconnectAsNew CTA")
        try expect(header.status?.label.contains("已结束") == false, "Unconfirmed .inProcess history must not falsely claim host exited")
        try expect(!header.canDetach && !header.requiresCloseConfirmation, "History-only session must hide detach and close without confirmation")
    }

    /// 06C-C §4.1 #2 + Prototype Defect 1 Fix: Forget default MUST be non-destructive; archive failures MUST NOT use "需要你".
    private static func testLifecycleDialogsNonDestructiveForgetAndArchiveSeparation() async throws {
        let forgetActiveSpec = TerminalLifecycleConfirmationSpec.forgetRunning(title: "prod-db")
        try expect(forgetActiveSpec.defaultAction?.kind == .forgetHistoryOnly, "Forget running default action MUST be forgetHistoryOnly")
        try expect(forgetActiveSpec.defaultAction?.isDestructive == false, "Prototype Defect 1: Forget default button MUST NOT be destructive")
        let destructiveForget = forgetActiveSpec.actions.first(where: { $0.kind == .forgetAndTerminate })
        try expect(destructiveForget?.isDestructive == true && destructiveForget?.isDefault == false,
                   "Terminate-and-forget button must be destructive and never default")

        let forgetEndedSpec = TerminalLifecycleConfirmationSpec.forgetHistory(title: "old-job")
        try expect(forgetEndedSpec.defaultAction == nil, "Forget ended history should not mark destructive delete as default")

        let closeActiveSpec = TerminalLifecycleConfirmationSpec.closeActive(title: "prod-db")
        try expect(closeActiveSpec.actions.contains(where: { $0.kind == .confirmCloseAndTerminate && $0.isDestructive && !$0.isDefault }),
                   "Close active session must require destructive non-default confirmation")

        let testRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 5, peerService: .peer, observedAt: Date())
        var failState = TerminalSessionState()
        failState.link = .attached(AirTTYTerminalAttachedInfo(
            sessionID: "s1", ptySessionID: "pty-1", route: testRoute, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        ))
        failState.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This iPad")
        failState.controlRole = .controller
        failState.checkpoint = TerminalCheckpointStatus(
            eligibility: .enabled,
            lastSavedAt: Date(timeIntervalSince1970: 1_700_000_000),
            failure: .capacityExceeded
        )
        let failDriver = P206CCFakeSessionDriver(state: failState, checkpointPolicy: .persist)
        let failHeader = TerminalSessionHeaderPresentation.make(from: failDriver)
        try expect(failHeader.archive.hasWarning, "Enabled checkpoint with failure must display warning")
        try expect(!failHeader.archive.usesNeedsYouAccent, "Archive failure MUST NOT use external-approval '需要你' accent")
        try expect(failHeader.archive.showsRetryAction, "Archive failure detail must allow retry save")

        var policyState = failState
        policyState.checkpoint = TerminalCheckpointStatus(eligibility: .disabled, lastSavedAt: nil, failure: nil)
        let sensitiveDriver = P206CCFakeSessionDriver(state: policyState, checkpointPolicy: .doNotPersist(.sensitive))
        let sensitiveHeader = TerminalSessionHeaderPresentation.make(from: sensitiveDriver)
        try expect(!sensitiveHeader.archive.hasWarning && !sensitiveHeader.archive.showsRetryAction && sensitiveHeader.archive.isPolicyDisabled,
                   "Sensitive doNotPersist policy must render as neutral policy, not failure")

        failDriver.pendingRemovalRetry = MobileTerminalRemovalRetryState(hostExitConfirmed: true)
        let retryHeader = TerminalSessionHeaderPresentation.make(from: failDriver)
        try expect(retryHeader.notice?.kind == .removalFailed(hostExitConfirmed: true), "Removal failure must surface inline retry notice")
        try expect(retryHeader.notice?.usesNeedsYouAccent == false, "Removal failure notice must not hijack external-approval '需要你' styling")
    }

    /// 06C-C §4.1 #3: Async search statuses, single generation ownership, async text snapshot.
    private static func testAsyncSearchSummaryAndSnapshotLoading() async throws {
        let driver = P206CCFakeSessionDriver()
        let ready = await driver.search(TerminalSearchQuery(text: "INFO"))
        try expect(TerminalSearchBarStatusFormatter.label(for: ready, queryEmpty: false) == "1 / 5", "Ready search summary must format 1-based index")
        let nextHit = await driver.moveSearch(.next)
        try expect(TerminalSearchBarStatusFormatter.label(for: nextHit, queryEmpty: false) == "2 / 5", "Next match must advance via driver.moveSearch")

        let truncated = await driver.search(TerminalSearchQuery(text: "many"))
        try expect(TerminalSearchBarStatusFormatter.label(for: truncated, queryEmpty: false) == "1 / 10,000+", "Truncated search must show 10,000+ ceiling")

        let noMatch = await driver.search(TerminalSearchQuery(text: "none"))
        try expect(TerminalSearchBarStatusFormatter.label(for: noMatch, queryEmpty: false) == "无匹配", "No matches status label mismatch")

        let invalidRegex = await driver.search(TerminalSearchQuery(text: "[", isRegex: true))
        try expect(TerminalSearchBarStatusFormatter.label(for: invalidRegex, queryEmpty: false) == "正则无效", "Invalid regex status label mismatch")

        driver.nextSearchSummary = TerminalSearchSummary(generation: 9, matchCount: 0, currentIndex: nil, truncated: false, status: .stale)
        let stale = await driver.search(TerminalSearchQuery(text: "x"))
        try expect(TerminalSearchBarStatusFormatter.label(for: stale, queryEmpty: false) == "结果已过期", "Stale search status label mismatch")

        let snap = await driver.captureTextSnapshot(maxScrollbackLines: 400)
        try expect(driver.captureSnapshotCallCount == 1 && !snap.scrollbackText.isEmpty, "Text snapshot must load asynchronously via driver.captureTextSnapshot")
    }

    /// 06C-C §4.1 #4: Offline peer conservatism, observer control flow, and motion tokens.
    private static func testOfflinePreservationObserverFlowAndMotionTokens() async throws {
        let offlineEntry = MobileTerminalActiveEntry(
            id: "peer-offline|pty-keep-99", openSessionID: nil, checkpointSessionID: UUID(),
            hostNodeID: "peer-offline", ptySessionID: "pty-keep-99", title: "db-migration",
            terminalTitle: nil, subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-offline"),
            routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: true, startedAt: Date().addingTimeInterval(-900), activity: .idlePrompt
        )
        let offlineCaps = TerminalRecoveryRowCapabilities.resolve(for: offlineEntry)
        try expect(offlineEntry.ptySessionID == "pty-keep-99", "Offline peer entry must preserve ptySessionID")
        try expect(!offlineCaps.canTerminate, "Offline peer row must hide remote terminate action")
        try expect(offlineCaps.canForgetHistoryOnly, "Offline peer row with local checkpoint still allows history-only forget")

        let obsRoute = AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 14, peerService: .peer, observedAt: Date())
        var obsState = TerminalSessionState()
        obsState.link = .attached(AirTTYTerminalAttachedInfo(
            sessionID: "conn-obs", ptySessionID: "pty-obs", route: obsRoute, resumed: true,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        ))
        obsState.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")
        obsState.controlRole = .observer
        let obsDriver = P206CCFakeSessionDriver(state: obsState)
        let h1 = TerminalSessionHeaderPresentation.make(from: obsDriver)
        try expect(h1.primaryAction == .requestControl && h1.status?.label == "旁观 · 只读", "Exclusive observer must show read-only status and requestControl button")

        _ = await obsDriver.requestControl()
        let h2 = TerminalSessionHeaderPresentation.make(from: obsDriver)
        try expect(h2.primaryAction == nil && h2.status?.label == "正在申请控制…" && h2.status?.showsProgress == true,
                   "Submitted control request must show pending progress and prevent duplicate tap")

        try expect(TerminalMotion.fadeQuickDuration == 0.15, "fade.quick duration must be 0.15s per interaction-motion.md §2")

        let unopenedManaged = MobileTerminalActiveEntry(
            id: "mac-studio|pty-keep-live", openSessionID: nil, checkpointSessionID: UUID(),
            hostNodeID: "mac-studio", ptySessionID: "pty-keep-live", title: "long-build",
            terminalTitle: nil, subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "mac-studio"),
            routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: false, startedAt: Date(), activity: .runningCommand
        )
        let fakeRecovery = P206CCFakeRecoveryController(snapshot: MobileTerminalRecoverySnapshot(
            activeEntries: [unopenedManaged], historyEntries: [],
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: [], lastErrorMessage: nil
        ))
        let coordinator = TerminalRecoveryActionCoordinator()
        coordinator.requestForget(unopenedManaged)
        try expect(coordinator.confirmationSpec?.defaultAction?.kind == .forgetHistoryOnly,
                   "Coordinator forget on active row must default to non-destructive forgetHistoryOnly")
        await coordinator.execute(.forgetHistoryOnly, using: fakeRecovery)
        try expect(fakeRecovery.forgottenActiveHistoryOnlyIDs == [unopenedManaged.id] && fakeRecovery.terminatedRemoteIDs.isEmpty,
                   "History-only forget must delete checkpoint without terminating running remote process")

        coordinator.requestForget(unopenedManaged)
        await coordinator.execute(.forgetAndTerminate, using: fakeRecovery)
        try expect(fakeRecovery.terminatedRemoteIDs == [unopenedManaged.id],
                   "Terminate-and-forget must terminate remote process")
    }

    /// Rework 1 Item 1 (P0): Unconfirmed exit & history-only MUST NEVER call `forget(false)` on close (§13.8.2, Ruling D).
    private static func testUnconfirmedExitAndHistoryOnlyNeverDeleteRecordOnClose() async throws {
        let presentationState = TerminalWorkspacePresentationState()

        // 1a. Unconfirmed `.ended(exitCode: nil, error: .unreachable)` preserves record on close (even repeated close!).
        var netErrState = TerminalSessionState()
        netErrState.link = .ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: "网络不可达"))
        let unconfirmedDriver = P206CCFakeSessionDriver(title: "prod-api", state: netErrState)
        unconfirmedDriver.nextForgetOutcome = .terminationUnconfirmed(error: AirTTYConnError(code: .unreachable, message: "网络不可达"))

        let unconfirmedHeader = TerminalSessionHeaderPresentation.make(from: unconfirmedDriver)
        try expect(unconfirmedHeader.closeBehavior == .preserveUnconfirmedExit,
                   "Unconfirmed .ended must use preserveUnconfirmedExit, never forgetConfirmedExit")
        try expect(unconfirmedHeader.canForget && unconfirmedHeader.forgetBehavior == .historyOnly,
                   "Unconfirmed .ended must expose explicit history-only forget entry")

        let firstAction = await TerminalSessionLifecycleRouter.performClose(
            for: unconfirmedDriver,
            presentation: unconfirmedHeader,
            presentationState: presentationState,
            onDetach: { await unconfirmedDriver.detach() },
            onForget: { terminating in await unconfirmedDriver.forget(terminating: terminating) }
        )
        try expect(firstAction == nil, "Unconfirmed .ended close must not open destructive close-active dialog")
        try expect(unconfirmedDriver.forgetCalls == [true],
                   "Unconfirmed .ended close must call forget(terminating: true), never forget(false)")

        // Second close MUST STILL NOT degrade to forget(false).
        let secondHeader = TerminalSessionHeaderPresentation.make(
            from: unconfirmedDriver,
            closeFeedbackFallback: presentationState.closeFeedback(for: unconfirmedDriver.id)
        )
        try expect(secondHeader.notice?.kind == .terminationUnconfirmed,
                   "Unconfirmed close must surface terminationUnconfirmed inline notice")
        try expect(secondHeader.notice?.primaryActionTitle == "仅删除历史",
                   "Unconfirmed close notice must offer explicit separate history-only action")
        _ = await TerminalSessionLifecycleRouter.performClose(
            for: unconfirmedDriver,
            presentation: secondHeader,
            presentationState: presentationState,
            onDetach: { await unconfirmedDriver.detach() },
            onForget: { terminating in await unconfirmedDriver.forget(terminating: terminating) }
        )
        try expect(unconfirmedDriver.forgetCalls == [true, true],
                   "Repeated close on unconfirmed .ended must NEVER degrade to forget(false)")

        // 1b. EOF (exitCode: nil, error: nil) and error-with-exitCode are also unconfirmed per §13.8.2.
        var eofState = TerminalSessionState()
        eofState.link = .ended(exitCode: nil, error: nil)
        let eofDriver = P206CCFakeSessionDriver(state: eofState)
        try expect(TerminalSessionHeaderPresentation.make(from: eofDriver).closeBehavior == .preserveUnconfirmedExit,
                   "EOF .ended(nil, nil) is unconfirmed exit per §13.8.2")

        var errWithCodeState = TerminalSessionState()
        errWithCodeState.link = .ended(exitCode: 0, error: AirTTYConnError(code: .timedOut, message: "timeout"))
        let errWithCodeDriver = P206CCFakeSessionDriver(state: errWithCodeState)
        try expect(TerminalSessionHeaderPresentation.make(from: errWithCodeDriver).closeBehavior == .preserveUnconfirmedExit,
                   ".ended with non-nil error is unconfirmed exit per §13.8.2")

        // 1c. Confirmed exit (exitCode != nil && error == nil), including non-zero exit code, closes via forget(false).
        var confirmedZeroState = TerminalSessionState()
        confirmedZeroState.link = .ended(exitCode: 0, error: nil)
        let confirmedZero = P206CCFakeSessionDriver(state: confirmedZeroState)
        let confirmedZeroHeader = TerminalSessionHeaderPresentation.make(from: confirmedZero)
        try expect(confirmedZeroHeader.closeBehavior == .forgetConfirmedExit,
                   "Confirmed exitCode=0, error=nil must close via forgetConfirmedExit")
        _ = await TerminalSessionLifecycleRouter.performClose(
            for: confirmedZero,
            presentation: confirmedZeroHeader,
            presentationState: presentationState,
            onDetach: { await confirmedZero.detach() },
            onForget: { terminating in await confirmedZero.forget(terminating: terminating) }
        )
        try expect(confirmedZero.forgetCalls == [false],
                   "Confirmed exit close must call forget(terminating: false) without confirmation")

        var confirmedNonZeroState = TerminalSessionState()
        confirmedNonZeroState.link = .ended(exitCode: 137, error: nil)
        let confirmedNonZero = P206CCFakeSessionDriver(state: confirmedNonZeroState)
        try expect(TerminalSessionHeaderPresentation.make(from: confirmedNonZero).closeBehavior == .forgetConfirmedExit,
                   "Non-zero exitCode with nil error also confirms host exit per §13.8.2")

        // 1d. History-only tab close MUST call detach() (preserving record) and NEVER forget(false).
        var histState = TerminalSessionState()
        histState.isHistoryOnly = true
        histState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))
        histState.checkpoint = TerminalCheckpointStatus(eligibility: .disabled, lastSavedAt: nil, failure: nil)
        let histDriver = P206CCFakeSessionDriver(title: "history-tab", state: histState)
        let histHeader = TerminalSessionHeaderPresentation.make(from: histDriver)
        try expect(histHeader.closeBehavior == .closeHistoryOnlyPreservingRecord,
                   "History-only close must preserve recovery record via local detach")
        try expect(histHeader.canForget && histHeader.forgetBehavior == .historyOnly,
                   "History-only tab must still expose explicit history-only forget entry even when checkpoint.eligibility == .disabled")

        _ = await TerminalSessionLifecycleRouter.performClose(
            for: histDriver,
            presentation: histHeader,
            presentationState: presentationState,
            onDetach: { await histDriver.detach() },
            onForget: { terminating in await histDriver.forget(terminating: terminating) }
        )
        try expect(histDriver.detachCallCount == 1 && histDriver.forgetCalls.isEmpty,
                   "Closing history-only tab must detach locally without calling forget(false)")

        let histForgetSpec = TerminalSessionLifecycleRouter.forgetConfirmationSpec(for: histDriver, presentation: histHeader)
        try expect(histForgetSpec.actions.contains(where: { $0.kind == .forgetHistoryOnly }),
                   "Explicit history-only forget dialog must offer forgetHistoryOnly")
        try expect(!histForgetSpec.actions.contains(where: { $0.kind == .forgetAndTerminate || $0.kind == .confirmTerminateRemote }),
                   "Explicit history-only forget dialog must NOT offer process termination")
        try expect(histForgetSpec.defaultAction?.isDestructive != true,
                   "Forget dialog default button must never be destructive")
    }

    /// Rework 1 Item 2 (P1): Offline unopened row must allow read-only history open, never be swallowed by dedup,
    /// and expose ONLY history-only forget (never terminate process).
    private static func testOfflineUnopenedRowReadOnlyEntryDedupAndHistoryOnlyForget() async throws {
        let cpID = UUID()
        let offlineUnopened = MobileTerminalActiveEntry(
            id: "peer-off|pty-off-1", openSessionID: nil, checkpointSessionID: cpID,
            hostNodeID: "peer-off", ptySessionID: "pty-off-1", title: "nightly-sync",
            terminalTitle: nil, subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-off"),
            routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: true, startedAt: Date().addingTimeInterval(-3600), activity: .idlePrompt
        )
        let matchingHistory = MobileTerminalHistoryEntry(
            id: cpID, hostNodeID: "peer-off", ptySessionID: "pty-off-1",
            title: "nightly-sync", subtitle: "Mac mini", savedAt: Date().addingTimeInterval(-600),
            hosting: .peerDaemon(nodeID: "peer-off"), isHostExitConfirmed: false, canReconnectAsNew: false
        )
        let offlineCaps = TerminalRecoveryRowCapabilities.resolve(for: offlineUnopened)
        try expect(!offlineCaps.canAttachOrFocus, "Offline unopened row cannot live-attach")
        try expect(offlineCaps.canViewLastScreen, "Offline unopened row with checkpoint MUST allow read-only last-screen open")
        try expect(!offlineCaps.canTerminate && !offlineCaps.canForgetRunning && offlineCaps.canForgetHistoryOnly,
                   "Offline unopened row must disallow terminate/forgetRunning and allow only forgetHistoryOnly")

        let rawWithCP = MobileTerminalRecoverySnapshot(
            activeEntries: [offlineUnopened], historyEntries: [matchingHistory],
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: ["peer-off"], lastErrorMessage: nil
        )
        let dedupWithCP = TerminalRecoveryGrouping.deduplicated(rawWithCP)
        try expect(dedupWithCP.activeEntries.count == 1 && dedupWithCP.historyEntries.isEmpty,
                   "Offline row with read-only capability deduplicates history without losing access")
        guard case .openHistory(let resolvedHistory) = TerminalRecoveryGrouping.openAction(for: dedupWithCP.activeEntries[0], in: rawWithCP),
              resolvedHistory.id == cpID else {
            throw P206CCFailure("Tapping offline unopened row must resolve to .openHistory(matchingHistory)")
        }

        // Case where active entry arrived without checkpointSessionID while matching history exists:
        // deduplication MUST NOT swallow the only read-only entry!
        let offlineWithoutCP = MobileTerminalActiveEntry(
            id: "peer-off|pty-off-2", openSessionID: nil, checkpointSessionID: nil,
            hostNodeID: "peer-off", ptySessionID: "pty-off-2", title: "backup-job",
            terminalTitle: nil, subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-off"),
            routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: true, startedAt: Date().addingTimeInterval(-1800), activity: .idlePrompt
        )
        let cpID2 = UUID()
        let history2 = MobileTerminalHistoryEntry(
            id: cpID2, hostNodeID: "peer-off", ptySessionID: "pty-off-2",
            title: "backup-job", subtitle: "Mac mini", savedAt: Date().addingTimeInterval(-300),
            hosting: .peerDaemon(nodeID: "peer-off"), isHostExitConfirmed: false, canReconnectAsNew: false
        )
        let rawNoCP = MobileTerminalRecoverySnapshot(
            activeEntries: [offlineWithoutCP], historyEntries: [history2],
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: ["peer-off"], lastErrorMessage: nil
        )
        let dedupNoCP = TerminalRecoveryGrouping.deduplicated(rawNoCP)
        let canOpenFromActive: Bool = {
            guard let row = dedupNoCP.activeEntries.first,
                  case .openHistory(let h) = TerminalRecoveryGrouping.openAction(for: row, in: rawNoCP) else { return false }
            return h.id == cpID2
        }()
        let survivesInHistory = dedupNoCP.historyEntries.contains(where: { $0.id == cpID2 })
        try expect(canOpenFromActive || survivesInHistory,
                   "Deduplication MUST NEVER swallow the only read-only entry for an offline unopened session")

        // Offline row forget coordinator MUST ONLY present history-only forget (never terminate process).
        let coordinator = TerminalRecoveryActionCoordinator()
        coordinator.requestForget(offlineUnopened)
        guard let offlineForgetSpec = coordinator.confirmationSpec else {
            throw P206CCFailure("Offline row with checkpoint must present forget confirmation")
        }
        try expect(offlineForgetSpec.actions.contains(where: { $0.kind == .forgetHistoryOnly }),
                   "Offline row forget dialog must offer forgetHistoryOnly")
        try expect(!offlineForgetSpec.actions.contains(where: { $0.kind == .forgetAndTerminate || $0.kind == .confirmTerminateRemote }),
                   "Offline row forget dialog MUST NOT offer process termination")
        try expect(offlineForgetSpec.defaultAction?.isDestructive != true,
                   "Offline row forget dialog default button must never be destructive")

        let fakeRecovery = P206CCFakeRecoveryController(snapshot: rawWithCP)
        await coordinator.execute(.forgetHistoryOnly, using: fakeRecovery)
        try expect(fakeRecovery.forgottenActiveHistoryOnlyIDs == [offlineUnopened.id] && fakeRecovery.terminatedRemoteIDs.isEmpty,
                   "Offline row forgetHistoryOnly must delete only local history and never terminate remote PTY")

        // Offline OPEN row also cannot terminate while peer is offline.
        let offlineOpen = MobileTerminalActiveEntry(
            id: "peer-off|pty-open-off", openSessionID: UUID(), checkpointSessionID: UUID(),
            hostNodeID: "peer-off", ptySessionID: "pty-open-off", title: "open-offline",
            terminalTitle: nil, subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-off"),
            routeSource: .session(nil), controlRole: .controller, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: true, startedAt: Date(), activity: .idlePrompt
        )
        let offlineOpenCaps = TerminalRecoveryRowCapabilities.resolve(for: offlineOpen)
        try expect(offlineOpenCaps.canAttachOrFocus && !offlineOpenCaps.canTerminate && !offlineOpenCaps.canForgetRunning && offlineOpenCaps.canForgetHistoryOnly,
                   "Offline open row must forbid terminate/forgetRunning while allowing focus & forgetHistoryOnly")
        coordinator.requestForget(offlineOpen)
        try expect(coordinator.confirmationSpec?.actions.contains(where: { $0.kind == .forgetAndTerminate }) == false,
                   "Offline open row forget dialog must NOT offer terminate")
    }

    /// Rework 1 Item 4 (P1): Tab rename policy, quota badge formatting, reconnect/restarting status, stream denial, chained sheets.
    private static func testParityTabRenameQuotaBadgeReconnectAndStreamDenial() async throws {
        // 4a. Tab rename normalization
        try expect(TerminalTabRenamePolicy.normalizedTitle("  prod-api  ") == "prod-api",
                   "Tab rename must trim leading/trailing whitespace")
        try expect(TerminalTabRenamePolicy.normalizedTitle("   \n\t ") == nil,
                   "Tab rename must reject empty or whitespace-only titles")

        // 4b. Reconnecting / DaemonRestarting always expose status + reconnectNow primary action
        var reconnectingState = TerminalSessionState()
        reconnectingState.link = .reconnecting(attempt: 2, retryIn: 3.0)
        let reconnectingDriver = P206CCFakeSessionDriver(state: reconnectingState)
        let reconnectingHeader = TerminalSessionHeaderPresentation.make(from: reconnectingDriver)
        try expect(reconnectingHeader.status != nil && reconnectingHeader.primaryAction == .reconnectNow,
                   "Reconnecting link must always expose status and reconnectNow action")

        var restartingState = TerminalSessionState()
        restartingState.link = .daemonRestarting
        let restartingDriver = P206CCFakeSessionDriver(state: restartingState)
        let restartingHeader = TerminalSessionHeaderPresentation.make(from: restartingDriver)
        try expect(restartingHeader.status?.label == "连接服务重启中…" && restartingHeader.primaryAction == .reconnectNow,
                   "Daemon restarting link must expose restarting status and reconnectNow action")

        // 4c. `.policyDenied` stream denial derivation
        var deniedState = TerminalSessionState()
        deniedState.link = .ended(
            exitCode: nil,
            error: AirTTYConnError(code: .policyDenied, message: "access revoked", reason: .revoked)
        )
        let deniedDriver = P206CCFakeSessionDriver(state: deniedState)
        let deniedHeader = TerminalSessionHeaderPresentation.make(from: deniedDriver)
        try expect(deniedHeader.streamDenial?.code == .policyDenied && deniedHeader.streamDenial?.reason == .revoked,
                   "Policy denied ended link must derive structured streamDenial for AirTTYConnectionStatusView")

        // 4d. Chained sheet transition queue (Snapshot -> SFTP / PortForward)
        let sheetState = TerminalWorkspacePresentationState()
        let sid = UUID()
        sheetState.dispatch(.openTextSnapshot, to: sid)
        try expect(sheetState.activeSheet?.kind == .openTextSnapshot, "Initial snapshot sheet must be active")
        sheetState.enqueueAfterDismiss(.openSFTP(initialPath: "/var/log"), to: sid)
        sheetState.activeSheet = nil
        sheetState.presentQueuedSheetIfNeeded()
        try expect(sheetState.activeSheet?.kind == .openSFTP(initialPath: "/var/log"),
                   "Queued SFTP sheet must present immediately after snapshot sheet dismissal")
    }
}
