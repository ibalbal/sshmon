import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm

/// Additional Rework 1 edge-case & parity assertions (kept in a separate file so all Swift files stay <= 500 lines).
@MainActor
enum P206CCRework1Tests {
    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw P206CCFailure(message) }
    }

    static func runAll() async throws {
        try testEOFUnconfirmedExitPresentation()
        try testPolicyDeniedSuppressesReconnectAction()
        try testUnconfirmedEndedDoNotPersistExposesExplicitEscapeHatch()
        try await testOfflineUnopenedPeerDaemonHostFallbackAndTerminateGuard()
        try await testCopySelectionOrVisibleScreenParityAndInProcessCloseCopy()
    }

    /// §13.8.2: EOF `.ended(exitCode: nil, error: nil)` MUST NOT claim host exited or show checkmark.
    private static func testEOFUnconfirmedExitPresentation() throws {
        var eofState = TerminalSessionState()
        eofState.link = .ended(exitCode: nil, error: nil)
        let driver = P206CCFakeSessionDriver(state: eofState)
        let header = TerminalSessionHeaderPresentation.make(from: driver)

        try expect(header.closeBehavior == .preserveUnconfirmedExit,
                   "EOF must use preserveUnconfirmedExit")
        try expect(header.status?.label.contains("会话已结束") == false,
                   "EOF .ended(nil, nil) must NOT claim 会话已结束")
        try expect(header.status?.symbol == "wifi.slash" && header.status?.isWarning == true,
                   "EOF .ended(nil, nil) must show warning wifi.slash badge, not checkmark")

        var confirmedState = TerminalSessionState()
        confirmedState.link = .ended(exitCode: 0, error: nil)
        let confirmedDriver = P206CCFakeSessionDriver(state: confirmedState)
        let confirmedHeader = TerminalSessionHeaderPresentation.make(from: confirmedDriver)
        try expect(confirmedHeader.status?.label == "会话已结束（退出码 0）"
                   && confirmedHeader.status?.symbol == "checkmark.circle"
                   && confirmedHeader.status?.isWarning == false,
                   "Confirmed exitCode=0 error=nil must display checkmark and exit code")
    }

    /// HEAD parity (`canReconnect`): `.policyDenied` stream denial must suppress `.reconnectAsNew`.
    private static func testPolicyDeniedSuppressesReconnectAction() throws {
        var deniedState = TerminalSessionState()
        deniedState.link = .ended(
            exitCode: nil,
            error: AirTTYConnError(code: .policyDenied, message: "access revoked", reason: .revoked)
        )
        let driver = P206CCFakeSessionDriver(state: deniedState)
        let header = TerminalSessionHeaderPresentation.make(from: driver)
        try expect(header.streamDenial?.code == .policyDenied,
                   "Policy denied must produce streamDenial")
        try expect(header.primaryAction == nil,
                   "Policy denied must suppress reconnectAsNew primary action (HEAD canReconnect parity)")
    }

    /// Unconfirmed ended session under `.doNotPersist` must still expose explicit forget/dismiss escape hatch.
    private static func testUnconfirmedEndedDoNotPersistExposesExplicitEscapeHatch() throws {
        var unconfirmedState = TerminalSessionState()
        unconfirmedState.link = .ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: "offline"))
        unconfirmedState.checkpoint = TerminalCheckpointStatus(eligibility: .disabled, lastSavedAt: nil, failure: nil)
        let unconfirmedDriver = P206CCFakeSessionDriver(
            state: unconfirmedState,
            checkpointPolicy: .doNotPersist(.unverifiedAccount)
        )
        let unconfirmedHeader = TerminalSessionHeaderPresentation.make(from: unconfirmedDriver)
        try expect(unconfirmedHeader.canForget && unconfirmedHeader.forgetBehavior == .historyOnly,
                   "Unconfirmed ended session under .doNotPersist must keep explicit history-only dismiss menu entry")

        var confirmedState = TerminalSessionState()
        confirmedState.link = .ended(exitCode: 0, error: nil)
        confirmedState.checkpoint = TerminalCheckpointStatus(eligibility: .disabled, lastSavedAt: nil, failure: nil)
        let confirmedDriver = P206CCFakeSessionDriver(
            state: confirmedState,
            checkpointPolicy: .doNotPersist(.sensitive)
        )
        let confirmedHeader = TerminalSessionHeaderPresentation.make(from: confirmedDriver)
        try expect(!confirmedHeader.canForget && confirmedHeader.closeBehavior == .forgetConfirmedExit,
                   "Confirmed ended .doNotPersist session without saved history hides redundant forget entry")
    }

    /// Offline unopened `.peerDaemon` entry with `hostNodeID == nil` must still resolve `.openHistory` (no dead chevron),
    /// and `TerminalRecoveryActionCoordinator` must refuse terminate requests for offline entries.
    private static func testOfflineUnopenedPeerDaemonHostFallbackAndTerminateGuard() async throws {
        let cpID = UUID()
        let entryMissingHostField = MobileTerminalActiveEntry(
            id: "peer-off|pty-fallback", openSessionID: nil, checkpointSessionID: cpID,
            hostNodeID: nil, ptySessionID: "pty-fallback", title: "offline-fallback",
            terminalTitle: nil, subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-off"),
            routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
            shareExpiresAt: nil, isPeerOffline: true, startedAt: Date().addingTimeInterval(-600), activity: .idlePrompt
        )
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entryMissingHostField)
        try expect(caps.canViewLastScreen, "Offline peerDaemon row with checkpoint must allow viewLastScreen")

        let emptyHistorySnap = MobileTerminalRecoverySnapshot(
            activeEntries: [entryMissingHostField], historyEntries: [],
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: ["peer-off"], lastErrorMessage: nil
        )
        guard case .openHistory(let synthesized) = TerminalRecoveryGrouping.openAction(for: entryMissingHostField, in: emptyHistorySnap),
              synthesized.id == cpID, synthesized.hostNodeID == "peer-off" else {
            throw P206CCFailure("Offline peerDaemon row must synthesize history entry using hosting nodeID instead of dead chevron")
        }

        let coordinator = TerminalRecoveryActionCoordinator()
        coordinator.requestTerminate(entryMissingHostField)
        try expect(coordinator.confirmationSpec == nil,
                   "requestTerminate must refuse offline entries (defense-in-depth)")

        let fakeRecovery = P206CCFakeRecoveryController(snapshot: emptyHistorySnap)
        await coordinator.execute(.confirmTerminateRemote, using: fakeRecovery)
        try expect(fakeRecovery.terminatedRemoteIDs.isEmpty,
                   "execute(.confirmTerminateRemote) must never terminate offline peer entries")
    }

    /// HEAD parity (`copySelectionOrScreen`) & accurate close dialog copy when detach is unavailable (`.inProcess`).
    private static func testCopySelectionOrVisibleScreenParityAndInProcessCloseCopy() async throws {
        let driver = P206CCFakeSessionDriver()
        driver.nextSelectedText = "selected-token"
        let selResult = await TerminalSessionClipboardAction.resolveCopyPayload(from: driver)
        try expect(selResult == "selected-token", "Selected text must take priority over visible screen")

        driver.nextSelectedText = nil
        let screenResult = await TerminalSessionClipboardAction.resolveCopyPayload(from: driver)
        try expect(screenResult == driver.snapshotPayload.visibleText,
                   "Empty selection must fall back to visible screen text (HEAD copySelectionOrScreen parity)")

        driver.snapshotPayload = MobileTerminalTextSnapshot(visibleText: "", scrollbackText: "")
        let emptyResult = await TerminalSessionClipboardAction.resolveCopyPayload(from: driver)
        try expect(emptyResult == nil, "Empty selection and empty visible screen must return nil")

        let managedSpec = TerminalLifecycleConfirmationSpec.closeActive(title: "prod-db", canDetach: true)
        try expect(managedSpec.message.contains("分离"), "Managed session close dialog should mention detach alternative")
        let directSpec = TerminalLifecycleConfirmationSpec.closeActive(title: "direct-ssh", canDetach: false)
        try expect(!directSpec.message.contains("分离"), "In-process session close dialog must not reference hidden detach menu item")
    }
}
