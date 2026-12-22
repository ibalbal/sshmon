#if DEBUG
import CoreGraphics
import Foundation
import Observation
import QuartzCore
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

/// Merged 06C-C recovery UI, lifecycle dialog, offline-row, visibility-based deferred attach,
/// and iPad wide header/notice height regression assertions (moved from the temporary 06C-C prototype host).
extension MobileIOSFeatureVerificationSuite {
    @Observable
    @MainActor
    final class RecoveryUISessionDriver: MobileTerminalSessionDriving {
        let id: UUID
        var title: String
        let subtitle: String
        let serverID: UUID?
        let target: AirTTYConnectionTarget
        let credentialSource: (any AirTTYCredentialSource)? = nil
        var hosting: TerminalHosting
        var ptySessionID: String?
        var canReconnectAsNew: Bool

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
        var currentAttachmentIdentity: TerminalAttachmentIdentity?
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
        @ObservationIgnored var snapshotPayload = MobileTerminalTextSnapshot(
            visibleText: "deploy@prod-db:~$ tail -n 3 app.log\n14:32:01 INFO checkpoint=ok",
            scrollbackText: "deploy@prod-db:~$ ls /var/log/app\n14:32:01 INFO checkpoint=ok"
        )
        private(set) var forgetModes: [TerminalForgetMode] = []
        private(set) var detachCallCount = 0
        @ObservationIgnored private(set) var deferredAttachCallCount = 0
        @ObservationIgnored private(set) var captureSnapshotCallCount = 0
        @ObservationIgnored private var nextSearchGeneration: UInt64 = 0

        init(
            id: UUID = UUID(), title: String = "prod-db", subtitle: String = "Mac Studio",
            hosting: TerminalHosting = .peerDaemon(nodeID: "peer-mac"), ptySessionID: String? = "pty-1",
            canReconnectAsNew: Bool = true, state: TerminalSessionState = TerminalSessionState(),
            checkpointPolicy: TerminalCheckpointContext.Policy? = .persist,
            isAwaitingDeferredAttach: Bool = false, routeSource: AirTTYRouteBadgeSource = .session(nil)
        ) {
            self.id = id; self.title = title; self.subtitle = subtitle; self.serverID = nil
            self.target = AirTTYConnectionTarget(serverID: "srv-1", host: "10.0.0.12", port: 22, username: "deploy", peerNodeID: "peer-mac", peerService: .peer)
            self.hosting = hosting; self.ptySessionID = ptySessionID; self.canReconnectAsNew = canReconnectAsNew
            self.state = state; self.checkpointPolicy = checkpointPolicy
            self.isAwaitingDeferredAttach = isAwaitingDeferredAttach; self.routeSource = routeSource
        }

        func consumePresentationEvent(id: UInt64) { if pendingPresentationEvent?.id == id { pendingPresentationEvent = nil } }
        @discardableResult func requestHostFocus() -> Bool { isHostFirstResponder = true; return true }
        @discardableResult func resignHostFocus() -> Bool { isHostFirstResponder = false; return true }
        func start() {}
        @discardableResult func attachIfDeferred() async -> AirTTYTerminalStartResult {
            deferredAttachCallCount += 1; isAwaitingDeferredAttach = false; return .started
        }
        func reconnectNow() {}
        func saveCheckpoint() async {}
        func detach() async { detachCallCount += 1 }
        @discardableResult func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
            _ = expected; return .confirmedHostExit(exitCode: 0)
        }
        @discardableResult func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
            forgetModes.append(mode)
            switch nextForgetOutcome {
            case .removalFailed(let c): pendingRemovalRetry = .init(hostExitConfirmed: c)
            case .forgotten: pendingRemovalRetry = nil
            case .denied(let r): lastCloseOutcome = .denied(reason: r)
            case .terminationUnconfirmed(let e): lastCloseOutcome = .attachmentEndedWithoutConfirmedExit(error: e)
            case .targetChanged: break
            }
            return nextForgetOutcome
        }
        @discardableResult func requestControl() async -> TerminalControlRequestResult { isRequestingControl = true; return .submitted }
        func send(_ input: TerminalInput) { _ = input }
        func paste(_ text: String) { _ = text }
        func confirmPendingMultilinePaste() { pendingMultilinePaste = nil }
        func cancelPendingMultilinePaste() { pendingMultilinePaste = nil }
        func confirmClipboardCopy(id: UUID) { _ = id }
        func cancelClipboardCopy(id: UUID) { _ = id }
        func requestPasteFromClipboard() {}
        func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
            _ = (request, target); return .written(bytes: 16)
        }
        func syncCustomSnippets(_ snippets: [TerminalSnippet]) { _ = snippets }
        func selectCustomSnippet(_ snippet: TerminalSnippet) { _ = snippet }
        func sendCommandText(_ command: String, executeImmediately: Bool) { _ = (command, executeImmediately) }
        func clearScrollback() {}
        func resetTerminalModes() {}
        func lockScrollback() {}
        func scrollToBottom() {}
        @discardableResult func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
            nextSearchGeneration &+= 1
            if let custom = nextSearchSummary { searchSummary = custom; return custom }
            let res: TerminalSearchSummary = if let query, !query.text.isEmpty {
                if query.isRegex && query.text == "[" { .init(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .invalidRegex) }
                else if query.text == "none" { .init(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches) }
                else if query.text == "many" { .init(generation: nextSearchGeneration, matchCount: 10_000, currentIndex: 0, truncated: true, status: .ready) }
                else { .init(generation: nextSearchGeneration, matchCount: 5, currentIndex: 0, truncated: false, status: .ready) }
            } else { .init(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared) }
            searchSummary = res; return res
        }
        @discardableResult func moveSearch(_ direction: TerminalSearchDirection) async -> TerminalSearchSummary {
            guard searchSummary.status == .ready, searchSummary.matchCount > 0 else { return searchSummary }
            let next = direction == .next ? ((searchSummary.currentIndex ?? 0) + 1) % searchSummary.matchCount : 0
            let updated = TerminalSearchSummary(generation: searchSummary.generation, matchCount: searchSummary.matchCount, currentIndex: next, truncated: searchSummary.truncated, status: .ready)
            searchSummary = updated; return updated
        }
        func selectedText() async -> String? { nextSelectedText }
        func screenText(range: TerminalTextRange) async -> String { _ = range; return snapshotPayload.visibleText }
        func captureTextSnapshot(maxScrollbackLines: Int) async -> MobileTerminalTextSnapshot {
            _ = maxScrollbackLines; captureSnapshotCallCount += 1; return snapshotPayload
        }
        func clearInputNotice() { state.inputNotice = nil }
        func clearRestoreGap() { state.restoreGap = false }
        func clearShellReplacedNotice() { state.shellReplacedNotice = false }
        func clearCloseOutcome() { lastCloseOutcome = nil }
        func clearReconnectFailure() { lastReconnectFailure = nil }
        func consumeFeedbackEvents(through sequence: UInt64) { recentFeedbackEvents.removeAll { $0.sequence <= sequence } }
        func adjustFontSize(by delta: CGFloat) { temporaryFontSizeOffset += delta; effectiveFontSize += delta }
        func resetFontSize() { effectiveFontSize -= temporaryFontSizeOffset; temporaryFontSizeOffset = 0 }
    }

    @Observable
    @MainActor
    final class RecoveryUIFakeController: MobileTerminalRecoveryControlling {
        var recoverySnapshot: MobileTerminalRecoverySnapshot
        @ObservationIgnored private(set) var forgottenActiveHistoryOnlyIDs: [String] = []
        @ObservationIgnored private(set) var terminatedRemoteIDs: [String] = []
        @ObservationIgnored var nextForgetOutcome: TerminalForgetOutcome = .forgotten

        init(snapshot: MobileTerminalRecoverySnapshot = .empty) { self.recoverySnapshot = snapshot }
        func refreshRecoveryEntries() async {}
        func attachActiveEntry(_ entry: MobileTerminalActiveEntry, presentWorkspace: Bool) async -> UUID? { _ = presentWorkspace; return entry.isShareGuest ? nil : UUID() }
        func openHistoryEntry(_ entry: MobileTerminalHistoryEntry, presentWorkspace: Bool) async -> UUID? { _ = presentWorkspace; return entry.id }
        func reconnectAsNewSession(from sessionID: UUID) async -> Result<UUID, AirTTYConnError> { _ = sessionID; return .success(UUID()) }
        func currentAttachmentIdentity(for sessionID: UUID) -> TerminalAttachmentIdentity? { _ = sessionID; return nil }
        @discardableResult func detachSession(id: UUID) async -> Bool { _ = id; return true }
        @discardableResult func forgetSession(id: UUID, mode: TerminalForgetMode) async -> TerminalForgetOutcome { _ = (id, mode); return nextForgetOutcome }
        @discardableResult func forgetUnopenedHistoryEntry(_ entry: MobileTerminalHistoryEntry) async -> TerminalForgetOutcome { _ = entry; return nextForgetOutcome }
        @discardableResult func forgetHistoryOnlyForUnopenedActiveEntry(_ entry: MobileTerminalActiveEntry) async -> TerminalForgetOutcome {
            forgottenActiveHistoryOnlyIDs.append(entry.id); return nextForgetOutcome
        }
        @discardableResult func terminateRemoteActiveEntry(_ entry: MobileTerminalActiveEntry) async -> Result<Void, AirTTYConnError> {
            terminatedRemoteIDs.append(entry.id); return .success(())
        }
    }

    @MainActor
    private final class DisplayFrameBarrier {
        private let continuation: CheckedContinuation<Void, Never>
        private var seenFirst = false
        private init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        static func wait() async {
            await withCheckedContinuation { cont in
                let barrier = DisplayFrameBarrier(cont)
                let link = CADisplayLink(target: barrier, selector: #selector(tick(_:)))
                link.add(to: .main, forMode: .common)
            }
        }
        @objc private func tick(_ link: CADisplayLink) {
            if !seenFirst { seenFirst = true; return }
            link.invalidate(); continuation.resume()
        }
    }

    static func runRecoveryUIAndParityChecks(
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("06C-C #1: Two-group deduplication, capabilities, offline unopened history fallback & share-guest gating") {
            let openID = UUID(), directHistoryID = UUID(), dupHistoryID = UUID(), offlineCP = UUID()
            let lanRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            let activeOpen = MobileTerminalActiveEntry(
                id: "peer-mac|pty-100", openSessionID: openID, checkpointSessionID: dupHistoryID,
                hostNodeID: "peer-mac", ptySessionID: "pty-100", title: "prod-db", terminalTitle: "psql",
                subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "peer-mac"),
                routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected))),
                controlRole: .controller, canWrite: true, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: false, startedAt: Date(), activity: .runningCommand
            )
            let dupRemote = MobileTerminalActiveEntry(
                id: "dup|pty-100", openSessionID: nil, checkpointSessionID: nil,
                hostNodeID: "peer-mac", ptySessionID: "pty-100", title: "prod-db", terminalTitle: nil,
                subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "peer-mac"),
                routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected))),
                controlRole: .observer, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: false, startedAt: Date(), activity: .idlePrompt
            )
            let shareGuest = MobileTerminalActiveEntry(
                id: "peer-mac|pty-guest", openSessionID: nil, checkpointSessionID: nil,
                hostNodeID: "peer-mac", ptySessionID: "pty-guest", title: "guest", terminalTitle: nil,
                subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "peer-mac"), routeSource: .session(nil),
                controlRole: nil, canWrite: false, isShareGuest: true, shareExpiresAt: Date().addingTimeInterval(600),
                isPeerOffline: false, startedAt: Date(), activity: .idlePrompt
            )
            let offlineUnopened = MobileTerminalActiveEntry(
                id: "peer-off|pty-off", openSessionID: nil, checkpointSessionID: offlineCP,
                hostNodeID: nil, ptySessionID: "pty-off", title: "nightly", terminalTitle: nil,
                subtitle: "Mac mini", hosting: .peerDaemon(nodeID: "peer-off"), routeSource: .session(nil),
                controlRole: nil, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: true, startedAt: Date().addingTimeInterval(-600), activity: .idlePrompt
            )
            let dupHistory = MobileTerminalHistoryEntry(
                id: dupHistoryID, hostNodeID: "peer-mac", ptySessionID: "pty-100", title: "prod-db",
                subtitle: "Mac Studio", savedAt: Date(), hosting: .peerDaemon(nodeID: "peer-mac"),
                isHostExitConfirmed: false, canReconnectAsNew: false
            )
            let directHistory = MobileTerminalHistoryEntry(
                id: directHistoryID, hostNodeID: "self-ios", ptySessionID: nil, title: "staging-ssh",
                subtitle: "deploy@198.51.100.10:22", savedAt: Date(), hosting: .inProcess,
                isHostExitConfirmed: false, canReconnectAsNew: true
            )
            let raw = MobileTerminalRecoverySnapshot(
                activeEntries: [activeOpen, dupRemote, shareGuest, offlineUnopened],
                historyEntries: [dupHistory, directHistory],
                isLoadingRemoteSessions: false, offlinePeerNodeIDs: ["peer-off"], lastErrorMessage: nil
            )
            let dedup = TerminalRecoveryGrouping.deduplicated(raw)
            let guestCaps = TerminalRecoveryRowCapabilities.resolve(for: shareGuest)
            let offlineCaps = TerminalRecoveryRowCapabilities.resolve(for: offlineUnopened)
            guard dedup.activeEntries.count == 3, dedup.activeEntries.first?.openSessionID == openID,
                  dedup.historyEntries.map(\.id) == [directHistoryID],
                  !guestCaps.canAttachOrFocus && guestCaps.canRevokeShare && !guestCaps.canForgetHistoryOnly,
                  !offlineCaps.canTerminate && offlineCaps.canViewLastScreen && offlineCaps.canForgetHistoryOnly else {
                throw TestFailure("Deduplication or capability matrix mismatch")
            }
            guard case .openHistory(let synthesized) = TerminalRecoveryGrouping.openAction(for: offlineUnopened, in: raw),
                  synthesized.id == offlineCP, synthesized.hostNodeID == "peer-off", !synthesized.canReconnectAsNew else {
                throw TestFailure("Offline unopened row must synthesize read-only history with canReconnectAsNew == false")
            }
            let coordinator = TerminalRecoveryActionCoordinator()
            coordinator.requestTerminate(offlineUnopened)
            guard coordinator.confirmationSpec == nil else { throw TestFailure("Offline row must refuse terminate confirmation") }
            coordinator.requestForget(offlineUnopened)
            guard let pendingOfflineForget = coordinator.pendingConfirmation,
                  coordinator.confirmationSpec?.actions.contains(where: { $0.kind == .forgetHistoryOnly }) == true,
                  coordinator.confirmationSpec?.actions.contains(where: { $0.kind == .forgetAndTerminate }) == false else {
                throw TestFailure("Offline row forget dialog must offer history-only exclusively")
            }
            let fakeRecovery = RecoveryUIFakeController(snapshot: raw)
            await coordinator.execute(.forgetHistoryOnly, pending: pendingOfflineForget, using: fakeRecovery)
            guard fakeRecovery.forgottenActiveHistoryOnlyIDs == [offlineUnopened.id], fakeRecovery.terminatedRemoteIDs.isEmpty else {
                throw TestFailure("Offline row history-only forget must not call terminateRemoteActiveEntry")
            }
        }

        await checkAsync("06C-C #2: Non-destructive forget default, archive/needs-you separation, EOF/policyDenied/unconfirmed-exit close rules & search/copy parity") {
            let forgetRun = TerminalLifecycleConfirmationSpec.forgetRunning(title: "prod-db")
            guard forgetRun.defaultAction?.kind == .forgetHistoryOnly, forgetRun.defaultAction?.isDestructive == false,
                  TerminalLifecycleConfirmationSpec.closeActive(title: "managed", canDetach: true).message.contains("分离"),
                  !TerminalLifecycleConfirmationSpec.closeActive(title: "direct", canDetach: false).message.contains("分离") else {
                throw TestFailure("Forget default or close dialog copy mismatch")
            }

            var eofState = TerminalSessionState(); eofState.link = .ended(exitCode: nil, error: nil)
            let eofDriver = RecoveryUISessionDriver(state: eofState)
            let eofHeader = TerminalSessionHeaderPresentation.make(from: eofDriver)
            guard eofHeader.closeBehavior == .preserveUnconfirmedExit,
                  eofHeader.status?.label.contains("会话已结束") == false,
                  eofHeader.status?.symbol == "wifi.slash" else {
                throw TestFailure("EOF .ended(nil, nil) must be unconfirmed warning, not confirmed exit")
            }
            let eofCoordinator = TerminalSessionConfirmationCoordinator()
            eofCoordinator.requestClose(
                for: eofDriver, presentation: eofHeader,
                onDetach: { await eofDriver.detach() },
                onForget: { mode in await eofDriver.forget(mode) }
            )
            try await MobileTerminalSessionControllerTests.waitUntil(description: "unconfirmed ended close detached") {
                eofDriver.detachCallCount == 1
            }
            guard eofCoordinator.pendingConfirmation == nil, eofDriver.forgetModes.isEmpty else {
                throw TestFailure("Unconfirmed ended close must detach without calling forget(.historyOnly)")
            }

            var confirmedState = TerminalSessionState(); confirmedState.link = .ended(exitCode: 0, error: nil)
            let confirmedDriver = RecoveryUISessionDriver(state: confirmedState)
            let confirmedHeader = TerminalSessionHeaderPresentation.make(from: confirmedDriver)
            let confirmedCoordinator = TerminalSessionConfirmationCoordinator()
            confirmedCoordinator.requestClose(
                for: confirmedDriver, presentation: confirmedHeader,
                onDetach: { await confirmedDriver.detach() },
                onForget: { mode in await confirmedDriver.forget(mode) }
            )
            try await MobileTerminalSessionControllerTests.waitUntil(description: "confirmed exit close forgot historyOnly") {
                confirmedDriver.forgetModes == [.historyOnly]
            }
            guard confirmedHeader.closeBehavior == .forgetConfirmedExit,
                  confirmedCoordinator.pendingConfirmation == nil,
                  confirmedDriver.detachCallCount == 0 else {
                throw TestFailure("Confirmed exit close must call forget(.historyOnly)")
            }

            var deniedState = TerminalSessionState()
            deniedState.link = .ended(exitCode: nil, error: AirTTYConnError(code: .policyDenied, message: "revoked", reason: .revoked))
            let deniedHeader = TerminalSessionHeaderPresentation.make(from: RecoveryUISessionDriver(state: deniedState))
            guard deniedHeader.streamDenial?.code == .policyDenied, deniedHeader.primaryAction == nil else {
                throw TestFailure("policyDenied must expose streamDenial and suppress reconnectAsNew")
            }

            // Archive failure must not use needs-you accent; sensitive policy must not appear as failure.
            var failState = TerminalSessionState()
            failState.checkpoint = .init(eligibility: .enabled, lastSavedAt: Date(), failure: .capacityExceeded)
            let failHeader = TerminalSessionHeaderPresentation.make(from: RecoveryUISessionDriver(state: failState, checkpointPolicy: .persist))
            var sensState = TerminalSessionState()
            sensState.checkpoint = .init(eligibility: .disabled, lastSavedAt: nil, failure: nil)
            let sensHeader = TerminalSessionHeaderPresentation.make(from: RecoveryUISessionDriver(state: sensState, checkpointPolicy: .doNotPersist(.sensitive)))
            guard failHeader.archive.hasWarning && !failHeader.archive.usesNeedsYouAccent && failHeader.archive.showsRetryAction,
                  !sensHeader.archive.hasWarning && sensHeader.archive.isPolicyDisabled else {
                throw TestFailure("Archive failure / policy presentation mismatch")
            }

            // Search formatter + clipboard copy selection/visible fallback + tab rename + chained sheets.
            let searchDriver = RecoveryUISessionDriver()
            guard TerminalSearchBarStatusFormatter.label(for: await searchDriver.search(.init(text: "INFO")), queryEmpty: false) == "1 / 5",
                  TerminalSearchBarStatusFormatter.label(for: await searchDriver.moveSearch(.next), queryEmpty: false) == "2 / 5",
                  TerminalSearchBarStatusFormatter.label(for: await searchDriver.search(.init(text: "many")), queryEmpty: false) == "1 / 10,000+",
                  TerminalSearchBarStatusFormatter.label(for: await searchDriver.search(.init(text: "none")), queryEmpty: false) == "无匹配",
                  TerminalSearchBarStatusFormatter.label(for: await searchDriver.search(.init(text: "[", isRegex: true)), queryEmpty: false) == "正则无效",
                  await TerminalSessionClipboardAction.resolveCopyPayload(from: searchDriver) == "14:32:01 INFO checkpoint=ok" else {
                throw TestFailure("Search status formatter or clipboard selection priority failed")
            }
            searchDriver.nextSelectedText = nil
            guard await TerminalSessionClipboardAction.resolveCopyPayload(from: searchDriver) == searchDriver.snapshotPayload.visibleText,
                  TerminalTabRenamePolicy.normalizedTitle("  api  ") == "api",
                  TerminalTabRenamePolicy.normalizedTitle("   ") == nil,
                  TerminalMotion.fadeQuickDuration == 0.15 else {
                throw TestFailure("Clipboard fallback, tab rename policy, or motion token mismatch")
            }

            let sheetState = TerminalWorkspacePresentationState()
            let sid = UUID()
            sheetState.dispatch(.openTextSnapshot, to: sid)
            sheetState.enqueueAfterDismiss(.openSFTP(initialPath: "/var/log"), to: sid)
            sheetState.activeSheet = nil
            sheetState.presentQueuedSheetIfNeeded()
            guard sheetState.activeSheet?.kind == .openSFTP(initialPath: "/var/log") else {
                throw TestFailure("Queued sheet did not present after dismissal")
            }
        }

        await checkAsync("06C-C #3: Visibility-based deferred attach (unfocused visible triggers, hidden does not) & iPad 1210pt compact header/notice height guard") {
            guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                throw TestFailure("No UIWindowScene")
            }
            var restoredState = TerminalSessionState()
            restoredState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))
            let visibleUnfocused = RecoveryUISessionDriver(title: "right-pane", state: restoredState, isAwaitingDeferredAttach: true)
            let hiddenTab = RecoveryUISessionDriver(title: "hidden-tab", state: restoredState, isAwaitingDeferredAttach: true)

            @MainActor func makePage(_ d: RecoveryUISessionDriver, isActive: Bool, isVisible: Bool) -> AnyView {
                AnyView(TerminalSessionPage(
                    session: d, isActive: isActive, isVisible: isVisible,
                    presentationState: TerminalWorkspacePresentationState(),
                    onFocusRequested: {}, onRequestDetach: {},
                    onRequestForget: { _ in .forgotten }, onRequestReconnectAsNew: { .success(UUID()) }
                ) { Color.black })
            }

            let window = UIWindow(windowScene: windowScene)
            window.frame = CGRect(x: 0, y: 0, width: 600, height: 600)
            let host = UIHostingController(rootView: AnyView(HStack(spacing: 0) {
                makePage(visibleUnfocused, isActive: false, isVisible: true)
                makePage(hiddenTab, isActive: false, isVisible: false)
            }))
            window.rootViewController = host; window.makeKeyAndVisible(); defer { window.isHidden = true }
            window.layoutIfNeeded()
            await DisplayFrameBarrier.wait(); await DisplayFrameBarrier.wait()
            guard visibleUnfocused.deferredAttachCallCount == 1, !visibleUnfocused.isAwaitingDeferredAttach,
                  hiddenTab.deferredAttachCallCount == 0, hiddenTab.isAwaitingDeferredAttach else {
                throw TestFailure("Visibility-based deferred attach initial check failed: vis=\(visibleUnfocused.deferredAttachCallCount) hid=\(hiddenTab.deferredAttachCallCount)")
            }

            host.rootView = AnyView(HStack(spacing: 0) {
                makePage(visibleUnfocused, isActive: false, isVisible: true)
                makePage(hiddenTab, isActive: false, isVisible: true)
            })
            window.layoutIfNeeded()
            await DisplayFrameBarrier.wait(); await DisplayFrameBarrier.wait()
            guard hiddenTab.deferredAttachCallCount == 1, !hiddenTab.isAwaitingDeferredAttach else {
                throw TestFailure("Newly visible unfocused pane must trigger attachIfDeferred()")
            }

            // Defect 2 guard: wide iPad (1210pt) header <= 72pt and notice <= 96pt (zero blank vertical expansion).
            let lan = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 3, peerService: .peer, observedAt: Date())
            var obsState = TerminalSessionState()
            obsState.link = .attached(.init(sessionID: "c1", ptySessionID: "p1", route: lan, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner))
            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")
            obsState.controlRole = .observer; obsState.restoreGap = true
            let obsDriver = RecoveryUISessionDriver(state: obsState, routeSource: .session(.init(route: lan, state: .connected)))
            let obsPres = TerminalSessionHeaderPresentation.make(from: obsDriver)

            let headerHost = UIHostingController(rootView: TerminalSessionHeaderBar(
                presentation: obsPres, sessionTitle: obsDriver.title, routeSource: obsDriver.routeSource,
                onRequestControl: {}, onReconnectNow: {}, onReconnectAsNew: {},
                onOpenCheckpointDetail: {}, onDetach: {}, onRequestClose: {}, onRequestForget: {}
            ).environment(\.dynamicTypeSize, .large).environment(\.horizontalSizeClass, .regular))
            headerHost.safeAreaRegions = []
            window.frame = CGRect(x: 0, y: 0, width: 1210, height: 800)
            window.rootViewController = headerHost
            let headerHeight = headerHost.sizeThatFits(in: CGSize(width: 1210, height: UIView.layoutFittingCompressedSize.height)).height
            guard headerHeight <= 72 else { throw TestFailure("iPad wide header height \(headerHeight)pt exceeded 72pt budget") }

            if let notice = obsPres.notice {
                let noticeHost = UIHostingController(rootView: TerminalSessionNoticeStrip(notice: notice, onPrimaryAction: {}, onDismiss: {})
                    .environment(\.dynamicTypeSize, .large).environment(\.horizontalSizeClass, .regular))
                noticeHost.safeAreaRegions = []
                window.rootViewController = noticeHost
                let noticeHeight = noticeHost.sizeThatFits(in: CGSize(width: 1210, height: UIView.layoutFittingCompressedSize.height)).height
                guard noticeHeight <= 96 else { throw TestFailure("iPad wide notice height \(noticeHeight)pt exceeded 96pt budget") }
            }
        }
    }
}
#endif
