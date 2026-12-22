import CoreGraphics
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SwiftTerm

// MARK: - Test Doubles Strictly Implementing Frozen Wave 0 Contracts

@Observable
@MainActor
final class P206CCFakeSessionDriver: MobileTerminalSessionDriving {
    let id: UUID
    var title: String
    let subtitle: String
    let serverID: UUID?
    let target: AirTTYConnectionTarget
    let credentialSource: (any AirTTYCredentialSource)? = nil
    var hosting: TerminalHosting
    var ptySessionID: String?

    var state: TerminalSessionState
    var isRequestingControl = false
    var checkpointPolicy: TerminalCheckpointContext.Policy?
    var isAwaitingDeferredAttach: Bool
    var routeSource: AirTTYRouteBadgeSource
    var sessionSnapshot: AirTTYSessionSnapshot?
    var lastCloseOutcome: TerminalCloseOutcome?
    var lastReconnectFailure: AirTTYConnError?
    var recentFeedbackEvents: [TerminalSessionFeedbackEvent] = []
    var feedbackSequence: UInt64 = 0
    var writeTarget: TerminalWriteTarget?
    var pendingRemovalRetry: MobileTerminalRemovalRetryState?

    var isHostMountedInWindow = true
    var isHostFirstResponder = false
    var pendingPresentationEvent: MobileTerminalPresentationEvent?
    var searchSummary = TerminalSearchSummary(generation: 0, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)

    var currentCols = 104
    var currentRows = 32
    var effectiveFontSize: CGFloat = 13.5
    var temporaryFontSizeOffset: CGFloat = 0
    var fontHUDRevision: UInt64 = 0
    var fontBoundaryHitCount: UInt64 = 0
    var pendingMultilinePaste: PendingMultilinePasteItem?
    var shareCollabID: String?
    var shareCollabPolicy: ShareCollabPolicy?

    @ObservationIgnored var nextSearchSummary: TerminalSearchSummary?
    @ObservationIgnored var nextSelectedText: String? = "14:32:01 INFO checkpoint=ok"
    @ObservationIgnored var nextForgetOutcome: TerminalForgetOutcome = .forgotten
    @ObservationIgnored var nextControlResult: TerminalControlRequestResult = .submitted
    @ObservationIgnored var snapshotPayload = MobileTerminalTextSnapshot(
        visibleText: "deploy@prod-db:~$ tail -n 3 app.log\n14:32:01 INFO checkpoint=ok\n14:32:12 INFO ready on http://localhost:5173",
        scrollbackText: "deploy@prod-db:~$ ls /var/log/app\n14:31:54 INFO pool=primary\n14:32:01 INFO checkpoint=ok\n14:32:12 INFO ready on http://localhost:5173"
    )
    @ObservationIgnored private(set) var searchQueries: [TerminalSearchQuery?] = []
    @ObservationIgnored private(set) var moveSearchDirections: [TerminalSearchDirection] = []
    @ObservationIgnored private(set) var forgetCalls: [Bool] = []
    @ObservationIgnored private(set) var detachCallCount = 0
    @ObservationIgnored private(set) var saveCheckpointCallCount = 0
    @ObservationIgnored private(set) var requestControlCallCount = 0
    @ObservationIgnored private(set) var deferredAttachCallCount = 0
    @ObservationIgnored private(set) var scrollToBottomCallCount = 0
    @ObservationIgnored private(set) var captureSnapshotCallCount = 0
    @ObservationIgnored private(set) var consumedEventIDs: [UInt64] = []
    @ObservationIgnored private var nextEventID: UInt64 = 0
    @ObservationIgnored private var nextSearchGeneration: UInt64 = 0
    @ObservationIgnored private let scrollGuard: TerminalStateGuard

    init(
        id: UUID = UUID(),
        title: String = "prod-db",
        subtitle: String = "Mac Studio · deploy@10.0.0.12",
        serverID: UUID? = nil,
        target: AirTTYConnectionTarget = AirTTYConnectionTarget(
            serverID: "srv-prod-db", host: "10.0.0.12", port: 22, username: "deploy",
            peerNodeID: "peer-mac-studio", peerService: .peer
        ),
        hosting: TerminalHosting = .peerDaemon(nodeID: "peer-mac-studio"),
        ptySessionID: String? = "pty-prod-db-01",
        state: TerminalSessionState = TerminalSessionState(),
        checkpointPolicy: TerminalCheckpointContext.Policy? = .persist,
        isAwaitingDeferredAttach: Bool = false,
        routeSource: AirTTYRouteBadgeSource = .session(nil)
    ) {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 10, scrollback: 200))
        let seeded = (1...30).map { "line-\($0)" }.joined(separator: "\r\n")
        _ = guardState.feed(Array(seeded.utf8)[...])
        self.scrollGuard = guardState
        var initialState = state
        initialState.scroll = guardState.scrollState
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.serverID = serverID
        self.target = target
        self.hosting = hosting
        self.ptySessionID = ptySessionID
        self.state = initialState
        self.checkpointPolicy = checkpointPolicy
        self.isAwaitingDeferredAttach = isAwaitingDeferredAttach
        self.routeSource = routeSource
    }

    func emitEvent(_ kind: MobileTerminalPresentationEvent.Kind) {
        nextEventID &+= 1
        pendingPresentationEvent = MobileTerminalPresentationEvent(id: nextEventID, kind: kind)
    }

    func consumePresentationEvent(id: UInt64) {
        consumedEventIDs.append(id)
        if pendingPresentationEvent?.id == id {
            pendingPresentationEvent = nil
        }
    }

    @discardableResult func requestHostFocus() -> Bool {
        guard isHostMountedInWindow, !state.isHistoryOnly else { return false }
        isHostFirstResponder = true
        return true
    }

    @discardableResult func resignHostFocus() -> Bool {
        isHostFirstResponder = false
        return true
    }

    func start() {}
    @discardableResult func attachIfDeferred() async -> AirTTYTerminalStartResult {
        deferredAttachCallCount += 1
        isAwaitingDeferredAttach = false
        return .started
    }
    func reconnectNow() {}
    func saveCheckpoint() async {
        saveCheckpointCallCount += 1
        state.checkpoint = TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: Date(), failure: nil)
    }
    func detach() async { detachCallCount += 1 }
    func close() async {}
    @discardableResult func forget(terminating: Bool) async -> TerminalForgetOutcome {
        forgetCalls.append(terminating)
        switch nextForgetOutcome {
        case .removalFailed(let confirmed):
            pendingRemovalRetry = MobileTerminalRemovalRetryState(hostExitConfirmed: confirmed)
        case .forgotten:
            pendingRemovalRetry = nil
        case .denied(let reason):
            lastCloseOutcome = .denied(reason: reason)
        case .terminationUnconfirmed(let err):
            lastCloseOutcome = .attachmentEndedWithoutConfirmedExit(error: err)
        }
        return nextForgetOutcome
    }
    @discardableResult func requestControl() async -> TerminalControlRequestResult {
        requestControlCallCount += 1
        if nextControlResult == .submitted { isRequestingControl = true }
        return nextControlResult
    }

    func send(_ input: TerminalInput) { _ = input }
    func paste(_ text: String) { _ = text }
    func confirmPendingMultilinePaste() { pendingMultilinePaste = nil }
    func cancelPendingMultilinePaste() { pendingMultilinePaste = nil }
    func requestPasteFromClipboard() {}
    func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
        _ = (request, target)
        return .written(bytes: 16)
    }
    func syncCustomSnippets(_ snippets: [TerminalSnippet]) { _ = snippets }
    func selectCustomSnippet(_ snippet: TerminalSnippet) { _ = snippet }
    func sendCommandText(_ command: String, executeImmediately: Bool) { _ = (command, executeImmediately) }
    func clearScrollback() {}
    func resetTerminalModes() {}
    func lockScrollback() { state.scroll = scrollGuard.scroll(.lines(-3)) }
    func scrollToBottom() {
        scrollToBottomCallCount += 1
        state.scroll = scrollGuard.scroll(.toBottom)
    }
    @discardableResult func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        searchQueries.append(query)
        nextSearchGeneration &+= 1
        if let custom = nextSearchSummary {
            searchSummary = custom
            return custom
        }
        let result: TerminalSearchSummary
        if let query, !query.text.isEmpty {
            if query.isRegex && query.text == "[" {
                result = TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .invalidRegex)
            } else if query.text == "none" {
                result = TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches)
            } else if query.text == "many" {
                result = TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 10_000, currentIndex: 0, truncated: true, status: .ready)
            } else {
                result = TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 5, currentIndex: 0, truncated: false, status: .ready)
            }
        } else {
            result = TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)
        }
        searchSummary = result
        return result
    }
    @discardableResult func moveSearch(_ direction: TerminalSearchDirection) async -> TerminalSearchSummary {
        moveSearchDirections.append(direction)
        guard searchSummary.status == .ready, searchSummary.matchCount > 0 else {
            let stale = TerminalSearchSummary(generation: searchSummary.generation, matchCount: 0, currentIndex: nil, truncated: false, status: .stale)
            searchSummary = stale
            return stale
        }
        let cur = searchSummary.currentIndex ?? 0
        let count = searchSummary.matchCount
        let next = direction == .next ? (cur + 1) % count : (cur + count - 1) % count
        let updated = TerminalSearchSummary(generation: searchSummary.generation, matchCount: count, currentIndex: next, truncated: searchSummary.truncated, status: .ready)
        searchSummary = updated
        return updated
    }
    func selectedText() async -> String? { nextSelectedText }
    func screenText(range: TerminalTextRange) async -> String { _ = range; return snapshotPayload.visibleText }
    func captureTextSnapshot(maxScrollbackLines: Int) async -> MobileTerminalTextSnapshot {
        _ = maxScrollbackLines
        captureSnapshotCallCount += 1
        return snapshotPayload
    }
    func clearInputNotice() { state.inputNotice = nil }
    func clearRestoreGap() { state.restoreGap = false }
    func clearShellReplacedNotice() { state.shellReplacedNotice = false }
    func clearReconnectFailure() { lastReconnectFailure = nil }
    func consumeFeedbackEvents(through sequence: UInt64) { recentFeedbackEvents.removeAll { $0.sequence <= sequence } }
    func adjustFontSize(by delta: CGFloat) { temporaryFontSizeOffset += delta; effectiveFontSize += delta; fontHUDRevision &+= 1 }
    func resetFontSize() { effectiveFontSize -= temporaryFontSizeOffset; temporaryFontSizeOffset = 0; fontHUDRevision &+= 1 }
}

@Observable
@MainActor
final class P206CCFakeRecoveryController: MobileTerminalRecoveryControlling {
    var recoverySnapshot: MobileTerminalRecoverySnapshot
    @ObservationIgnored private(set) var attachedActiveIDs: [String] = []
    @ObservationIgnored private(set) var openedHistoryIDs: [UUID] = []
    @ObservationIgnored private(set) var reconnectedFromIDs: [UUID] = []
    @ObservationIgnored private(set) var detachedIDs: [UUID] = []
    @ObservationIgnored private(set) var forgottenSessions: [(UUID, Bool)] = []
    @ObservationIgnored private(set) var forgottenHistoryIDs: [UUID] = []
    @ObservationIgnored private(set) var forgottenActiveHistoryOnlyIDs: [String] = []
    @ObservationIgnored private(set) var terminatedRemoteIDs: [String] = []
    @ObservationIgnored var nextForgetOutcome: TerminalForgetOutcome = .forgotten

    init(snapshot: MobileTerminalRecoverySnapshot = .empty) {
        self.recoverySnapshot = snapshot
    }

    func refreshRecoveryEntries() async {}
    func attachActiveEntry(_ entry: MobileTerminalActiveEntry, presentWorkspace: Bool) async -> UUID? {
        _ = presentWorkspace
        guard !entry.isShareGuest else { return nil }
        attachedActiveIDs.append(entry.id)
        return entry.openSessionID ?? UUID()
    }
    func openHistoryEntry(_ entry: MobileTerminalHistoryEntry, presentWorkspace: Bool) async -> UUID? {
        _ = presentWorkspace
        openedHistoryIDs.append(entry.id)
        return entry.id
    }
    func reconnectAsNewSession(from sessionID: UUID) async -> UUID? {
        reconnectedFromIDs.append(sessionID)
        return UUID()
    }
    @discardableResult func detachSession(id: UUID) async -> Bool {
        detachedIDs.append(id)
        return true
    }
    @discardableResult func forgetSession(id: UUID, terminating: Bool) async -> TerminalForgetOutcome {
        forgottenSessions.append((id, terminating))
        return nextForgetOutcome
    }
    @discardableResult func forgetUnopenedHistoryEntry(_ entry: MobileTerminalHistoryEntry) async -> TerminalForgetOutcome {
        forgottenHistoryIDs.append(entry.id)
        return nextForgetOutcome
    }
    @discardableResult func forgetHistoryOnlyForUnopenedActiveEntry(_ entry: MobileTerminalActiveEntry) async -> TerminalForgetOutcome {
        forgottenActiveHistoryOnlyIDs.append(entry.id)
        return nextForgetOutcome
    }
    @discardableResult func terminateRemoteActiveEntry(_ entry: MobileTerminalActiveEntry) async -> Result<Void, AirTTYConnError> {
        terminatedRemoteIDs.append(entry.id)
        return .success(())
    }
}

struct P206CCFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}
