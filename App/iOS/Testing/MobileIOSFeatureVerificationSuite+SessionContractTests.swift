#if DEBUG
import CoreGraphics
import Foundation
import QuartzCore
import SSHMonCore
import SwiftTerm
import UIKit

extension MobileIOSFeatureVerificationSuite {
    @MainActor
    private final class FakeMobileWindowRenderThreadProvider: MobileWindowRenderThreadProviding {
        private(set) var attachedSurfaceIDs: [UInt64] = []
        private(set) var detachedSurfaceIDs: [UInt64] = []
        private let thread = TerminalWindowRenderThread(name: "test.ios.contract")
        deinit { thread.invalidate() }

        func renderThread(for window: UIWindow) -> TerminalWindowRenderThread { _ = window; return thread }
        func attachPane(surface: TerminalRenderSurface, layer: CAMetalLayer, in window: UIWindow, completion: (@Sendable () -> Void)?) {
            _ = (layer, window); attachedSurfaceIDs.append(surface.surfaceID); completion?()
        }
        func movePane(surface: TerminalRenderSurface, layer: CAMetalLayer, from sourceWindow: UIWindow, to destinationWindow: UIWindow, completion: (@Sendable () -> Void)?) {
            _ = (layer, sourceWindow, destinationWindow); detachedSurfaceIDs.append(surface.surfaceID); attachedSurfaceIDs.append(surface.surfaceID); completion?()
        }
        func detachPane(surfaceID: UInt64, from window: UIWindow, completion: (@Sendable (Bool) -> Void)?) {
            _ = window; detachedSurfaceIDs.append(surfaceID); completion?(true)
        }
    }

    @MainActor
    private final class FakeMobileTerminalSessionDriver: MobileTerminalSessionDriving {
        let id: UUID
        var title: String
        let subtitle: String
        let serverID: UUID?
        let target: AirTTYConnectionTarget
        let credentialSource: (any AirTTYCredentialSource)? = nil
        var hosting: TerminalHosting
        var ptySessionID: String?
        var canReconnectAsNew = true

        var state: TerminalSessionState
        var isRequestingControl = false
        var checkpointPolicy: TerminalCheckpointContext.Policy?
        var isAwaitingDeferredAttach: Bool
        var routeSource: AirTTYRouteBadgeSource = .session(nil)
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

        var currentCols = 80
        var currentRows = 24
        var effectiveFontSize: CGFloat = 13.0
        var temporaryFontSizeOffset: CGFloat = 0
        var fontHUDRevision: UInt64 = 0
        var fontBoundaryHitCount: UInt64 = 0
        var pendingMultilinePaste: PendingMultilinePasteItem?
        var shareCollabID: String?
        var shareCollabPolicy: ShareCollabPolicy?

        private var nextEventID: UInt64 = 0
        private var nextSearchGeneration: UInt64 = 0
        private let scrollGuard: TerminalStateGuard
        private(set) var syncedSnippets: [TerminalSnippet] = []
        private(set) var sentInputs: [TerminalInput] = []
        private(set) var pastedTexts: [String] = []
        private(set) var moveSearchGenerations: [UInt64] = []
        private(set) var scrollLockCalls = 0
        private(set) var scrollToBottomCalls = 0
        private(set) var recordedCloseTargets: [TerminalAttachmentIdentity] = []
        private(set) var recordedForgetModes: [TerminalForgetMode] = []

        var nextDeferredAttachResult: AirTTYTerminalStartResult = .started
        var nextControlRequestResult: TerminalControlRequestResult = .submitted
        var nextCloseOutcome: TerminalCloseOutcome = .confirmedHostExit(exitCode: 0)
        var nextForgetOutcome: TerminalForgetOutcome = .forgotten
        var nextDeliveryResult: TerminalDeliveryResult = .rejected(.notAttached)

        init(
            id: UUID = UUID(),
            title: String = "prod-01",
            subtitle: String = "deploy@192.0.2.10:22",
            serverID: UUID? = nil,
            target: AirTTYConnectionTarget = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "192.0.2.10", port: 22, username: "deploy"),
            hosting: TerminalHosting = .peerDaemon(nodeID: "peer-mac"),
            ptySessionID: String? = "pty-1",
            state: TerminalSessionState = TerminalSessionState(),
            checkpointPolicy: TerminalCheckpointContext.Policy? = .persist,
            isAwaitingDeferredAttach: Bool = false,
            seedScrollbackLines: Int = 0
        ) {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 10, scrollback: 200))
            if seedScrollbackLines > 0 {
                let sample = (1...seedScrollbackLines).map { "line-\($0)" }.joined(separator: "\r\n")
                _ = guardState.feed(Array(sample.utf8)[...])
            }
            self.scrollGuard = guardState
            var seededState = state
            seededState.scroll = guardState.scrollState
            self.id = id; self.title = title; self.subtitle = subtitle; self.serverID = serverID
            self.target = target; self.hosting = hosting; self.ptySessionID = ptySessionID
            self.state = seededState; self.checkpointPolicy = checkpointPolicy; self.isAwaitingDeferredAttach = isAwaitingDeferredAttach
        }

        func emitPresentationEvent(_ kind: MobileTerminalPresentationEvent.Kind) {
            nextEventID &+= 1
            pendingPresentationEvent = MobileTerminalPresentationEvent(id: nextEventID, kind: kind)
        }

        func consumePresentationEvent(id: UInt64) {
            if pendingPresentationEvent?.id == id { pendingPresentationEvent = nil }
        }

        @discardableResult
        func requestHostFocus() -> Bool { guard isHostMountedInWindow, !state.isHistoryOnly else { return false }; isHostFirstResponder = true; return true }
        @discardableResult func resignHostFocus() -> Bool { isHostFirstResponder = false; return true }
        func start() {}
        @discardableResult func attachIfDeferred() async -> AirTTYTerminalStartResult { if nextDeferredAttachResult == .started { isAwaitingDeferredAttach = false }; return nextDeferredAttachResult }
        func reconnectNow() {}
        func saveCheckpoint() async {}
        func detach() async {}
        @discardableResult func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome { recordedCloseTargets.append(expected); return nextCloseOutcome }
        @discardableResult func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
            recordedForgetModes.append(mode)
            switch nextForgetOutcome {
            case .removalFailed(let confirmed): pendingRemovalRetry = MobileTerminalRemovalRetryState(hostExitConfirmed: confirmed)
            case .forgotten: pendingRemovalRetry = nil
            case .denied, .terminationUnconfirmed, .targetChanged: break
            }
            return nextForgetOutcome
        }
        @discardableResult func requestControl() async -> TerminalControlRequestResult { if nextControlRequestResult == .submitted { isRequestingControl = true }; return nextControlRequestResult }

        func send(_ input: TerminalInput) { sentInputs.append(input) }
        func paste(_ text: String) { pastedTexts.append(text) }
        func confirmPendingMultilinePaste() {
            guard let pending = pendingMultilinePaste else { return }
            pastedTexts.append(pending.text); pendingMultilinePaste = nil
        }
        func cancelPendingMultilinePaste() { pendingMultilinePaste = nil }
        func confirmClipboardCopy(id: UUID) { _ = id }
        func cancelClipboardCopy(id: UUID) { _ = id }
        func requestPasteFromClipboard() {}
        func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
            _ = (request, target); return nextDeliveryResult
        }

        func syncCustomSnippets(_ snippets: [TerminalSnippet]) { syncedSnippets = snippets }
        func selectCustomSnippet(_ snippet: TerminalSnippet) {
            if snippet.requiresVariableInput {
                emitPresentationEvent(.openSnippets(parameterSnippet: snippet))
            } else {
                sendCommandText(snippet.commandTemplate, executeImmediately: snippet.autoExecute)
            }
        }
        func sendCommandText(_ command: String, executeImmediately: Bool) {
            send(.text(executeImmediately ? command + "\r" : command))
        }

        func clearScrollback() {}
        func resetTerminalModes() {}

        func lockScrollback() {
            guard canLockScrollback else { return }
            scrollLockCalls += 1
            state.scroll = scrollGuard.scroll(.lines(-1))
        }

        func scrollToBottom() {
            scrollToBottomCalls += 1
            state.scroll = scrollGuard.scroll(.toBottom)
        }

        @discardableResult
        func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
            nextSearchGeneration &+= 1
            let result: TerminalSearchSummary = if query == nil {
                TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)
            } else {
                TerminalSearchSummary(generation: nextSearchGeneration, matchCount: 3, currentIndex: 0, truncated: false, status: .ready)
            }
            searchSummary = result
            return result
        }

        @discardableResult
        func moveSearch(_ direction: TerminalSearchDirection) async -> TerminalSearchSummary {
            let gen = searchSummary.generation
            moveSearchGenerations.append(gen)
            guard gen > 0, searchSummary.matchCount > 0 else {
                let stale = TerminalSearchSummary(generation: gen, matchCount: 0, currentIndex: nil, truncated: false, status: .stale)
                searchSummary = stale
                return stale
            }
            let current = searchSummary.currentIndex ?? 0
            let next = direction == .next ? (current + 1) % searchSummary.matchCount : (current + searchSummary.matchCount - 1) % searchSummary.matchCount
            let updated = TerminalSearchSummary(generation: gen, matchCount: searchSummary.matchCount, currentIndex: next, truncated: searchSummary.truncated, status: .ready)
            searchSummary = updated
            return updated
        }

        func selectedText() async -> String? { "selected" }
        func screenText(range: TerminalTextRange) async -> String { _ = range; return "line0\nline1" }
        func captureTextSnapshot(maxScrollbackLines: Int) async -> MobileTerminalTextSnapshot {
            _ = maxScrollbackLines; return MobileTerminalTextSnapshot(visibleText: "visible", scrollbackText: "scrollback")
        }
        func clearInputNotice() { state.inputNotice = nil }
        func clearRestoreGap() { state.restoreGap = false }
        func clearShellReplacedNotice() { state.shellReplacedNotice = false }
        func clearCloseOutcome() { lastCloseOutcome = nil }
        func clearReconnectFailure() { lastReconnectFailure = nil }
        func consumeFeedbackEvents(through sequence: UInt64) { recentFeedbackEvents.removeAll { $0.sequence <= sequence } }
        func adjustFontSize(by delta: CGFloat) { temporaryFontSizeOffset += delta; effectiveFontSize += delta; fontHUDRevision &+= 1 }
        func resetFontSize() { effectiveFontSize -= temporaryFontSizeOffset; temporaryFontSizeOffset = 0; fontHUDRevision &+= 1 }
    }

    @MainActor
    private final class FakeMobileTerminalRecoveryController: MobileTerminalRecoveryControlling {
        var recoverySnapshot: MobileTerminalRecoverySnapshot
        var openSessionIDs: Set<UUID>
        var nextForgetOutcome: TerminalForgetOutcome = .forgotten
        private(set) var forgottenActiveHistoryIDs: [UUID] = []
        private(set) var forgottenUnopenedHistoryIDs: [UUID] = []
        private(set) var terminatedRemotePTYIDs: [String] = []

        init(snapshot: MobileTerminalRecoverySnapshot, openSessionIDs: Set<UUID> = []) {
            self.recoverySnapshot = snapshot; self.openSessionIDs = openSessionIDs
        }

        func refreshRecoveryEntries() async {}
        func attachActiveEntry(_ entry: MobileTerminalActiveEntry, presentWorkspace: Bool) async -> UUID? {
            _ = presentWorkspace; guard !entry.isShareGuest else { return nil }; return entry.openSessionID ?? UUID()
        }
        func openHistoryEntry(_ entry: MobileTerminalHistoryEntry, presentWorkspace: Bool) async -> UUID? {
            _ = presentWorkspace; openSessionIDs.insert(entry.id); return entry.id
        }
        func reconnectAsNewSession(from sessionID: UUID) async -> Result<UUID, AirTTYConnError> {
            _ = sessionID; let id = UUID(); openSessionIDs.insert(id); return .success(id)
        }
        func currentAttachmentIdentity(for sessionID: UUID) -> TerminalAttachmentIdentity? {
            _ = sessionID; return nil
        }
        @discardableResult
        func detachSession(id: UUID) async -> Bool { openSessionIDs.remove(id); return true }
        @discardableResult
        func forgetSession(id: UUID, mode: TerminalForgetMode) async -> TerminalForgetOutcome {
            _ = mode; if nextForgetOutcome == .forgotten { openSessionIDs.remove(id) }; return nextForgetOutcome
        }
        @discardableResult
        func forgetUnopenedHistoryEntry(_ entry: MobileTerminalHistoryEntry) async -> TerminalForgetOutcome {
            forgottenUnopenedHistoryIDs.append(entry.id)
            if nextForgetOutcome == .forgotten { recoverySnapshot.historyEntries.removeAll { $0.id == entry.id } }
            return nextForgetOutcome
        }
        @discardableResult
        func forgetHistoryOnlyForUnopenedActiveEntry(_ entry: MobileTerminalActiveEntry) async -> TerminalForgetOutcome {
            guard entry.openSessionID == nil, let checkpointID = entry.checkpointSessionID else {
                return .removalFailed(hostExitConfirmed: false)
            }
            forgottenActiveHistoryIDs.append(checkpointID)
            if nextForgetOutcome == .forgotten,
               let idx = recoverySnapshot.activeEntries.firstIndex(where: { $0.id == entry.id }) {
                let old = recoverySnapshot.activeEntries[idx]
                recoverySnapshot.activeEntries[idx] = MobileTerminalActiveEntry(
                    id: old.id, openSessionID: old.openSessionID, checkpointSessionID: nil,
                    hostNodeID: old.hostNodeID, ptySessionID: old.ptySessionID, title: old.title,
                    terminalTitle: old.terminalTitle, subtitle: old.subtitle, hosting: old.hosting,
                    routeSource: old.routeSource, controlRole: old.controlRole, canWrite: old.canWrite,
                    isShareGuest: old.isShareGuest, shareExpiresAt: old.shareExpiresAt,
                    isPeerOffline: old.isPeerOffline, startedAt: old.startedAt, activity: old.activity
                )
            }
            return nextForgetOutcome
        }
        @discardableResult
        func terminateRemoteActiveEntry(_ entry: MobileTerminalActiveEntry) async -> Result<Void, AirTTYConnError> {
            guard let ptyID = entry.ptySessionID, !ptyID.isEmpty else {
                return .failure(AirTTYConnError(code: .invalidRequest, message: "missing ptySessionID"))
            }
            terminatedRemotePTYIDs.append(ptyID)
            recoverySnapshot.activeEntries.removeAll { $0.id == entry.id }
            return .success(())
        }
    }

    static func runSessionContractChecks(
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("Wave 0 Contracts: Core visibility, focus, presentation events, search owner, snippets, scroll lock & history-only active forget") {
            // Compile-time cross-module visibility proof (plain `import SSHMonCore`, no @testable).
            let _: (TerminalSessionCore) -> Bool = \.isAwaitingDeferredAttach
            let _: (TerminalSessionCore) -> String? = \.hostedPTYSessionID
            let _: (TerminalSessionCore) -> TerminalAttachmentIdentity? = \.currentAttachmentIdentity
            let _: @MainActor (TerminalSessionCore, TerminalAttachmentIdentity) async -> TerminalCloseOutcome = {
                await $0.close(expecting: $1)
            }
            let _: @MainActor (TerminalSessionCore, TerminalForgetMode) async -> TerminalForgetOutcome = {
                await $0.forget($1)
            }

            let route = AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 12, peerService: .peer, observedAt: Date())
            let attachedInfo = AirTTYTerminalAttachedInfo(
                sessionID: "conn-1", ptySessionID: "pty-1", route: route, resumed: true,
                replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            )
            var restoredState = TerminalSessionState()
            restoredState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))
            let driver = FakeMobileTerminalSessionDriver(state: restoredState, isAwaitingDeferredAttach: true, seedScrollbackLines: 30)
            driver.start()
            guard driver.isAwaitingDeferredAttach, !driver.isConnectedAndControlConfirmed,
                  !driver.hasLiveOrConnectingTransport else {
                throw TestFailure("Deferred restored session must not report connected or live transport before attach + controlState")
            }

            // Corrupt-checkpoint fallback in .deferredAttach keeps link == .connecting while transport
            // has not started yet; hasLiveOrConnectingTransport must exclude isAwaitingDeferredAttach.
            var corruptFallbackState = TerminalSessionState()
            corruptFallbackState.link = .connecting
            let corruptDeferredDriver = FakeMobileTerminalSessionDriver(
                state: corruptFallbackState,
                isAwaitingDeferredAttach: true
            )
            corruptDeferredDriver.start()
            guard corruptDeferredDriver.state.link == .connecting,
                  corruptDeferredDriver.isAwaitingDeferredAttach,
                  !corruptDeferredDriver.hasLiveOrConnectingTransport else {
                throw TestFailure("Corrupt-checkpoint deferred fallback (link == .connecting, awaiting attach) must report hasLiveOrConnectingTransport == false")
            }
            guard await corruptDeferredDriver.attachIfDeferred() == .started,
                  !corruptDeferredDriver.isAwaitingDeferredAttach,
                  corruptDeferredDriver.hasLiveOrConnectingTransport else {
                throw TestFailure("After attachIfDeferred launches transport, connecting session must report hasLiveOrConnectingTransport == true")
            }

            guard await driver.attachIfDeferred() == .started, !driver.isAwaitingDeferredAttach else {
                throw TestFailure("attachIfDeferred should launch deferred transport once")
            }
            driver.state.link = .attached(attachedInfo)
            driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")
            driver.state.controlRole = .observer
            guard driver.isConnectedAndControlConfirmed, !driver.state.canWrite, driver.isPTYInputLocked else {
                throw TestFailure("Exclusive observer must be connected but read-only")
            }
            guard await driver.requestControl() == .submitted, driver.isRequestingControl else {
                throw TestFailure("requestControl should enter pending state")
            }

            // Item 4: Host focus query / request / resign.
            guard driver.isHostMountedInWindow, !driver.isHostFirstResponder,
                  driver.requestHostFocus(), driver.isHostFirstResponder,
                  driver.resignHostFocus(), !driver.isHostFirstResponder else {
                throw TestFailure("Host focus request/resign contract failed")
            }
            driver.isHostMountedInWindow = false
            guard !driver.requestHostFocus(), !driver.isHostFirstResponder else {
                throw TestFailure("Unmounted host must reject focus request")
            }
            driver.isHostMountedInWindow = true

            // Item 5: Single search generation owner in 06C-B + B -> C presentation event outlet.
            let found = await driver.search(TerminalSearchQuery(text: "error"))
            let nextHit = await driver.moveSearch(.next)
            guard found.generation == 1, driver.searchSummary == nextHit,
                  nextHit.generation == 1, nextHit.currentIndex == 1,
                  driver.moveSearchGenerations == [1] else {
                throw TestFailure("06C-B must uniquely hold and reuse Core search generation")
            }
            let cleared = await driver.search(nil)
            guard cleared.status == .cleared, driver.searchSummary.status == .cleared else {
                throw TestFailure("Clearing search must update searchSummary")
            }
            driver.emitPresentationEvent(.toggleSearch)
            let ev1 = driver.pendingPresentationEvent
            guard ev1?.kind == .toggleSearch else { throw TestFailure("Missing toggleSearch presentation event") }
            driver.consumePresentationEvent(id: (ev1?.id ?? 0) &+ 1)
            guard driver.pendingPresentationEvent == ev1 else { throw TestFailure("Mismatched consume ID must not clear event") }
            driver.consumePresentationEvent(id: ev1?.id ?? 0)
            guard driver.pendingPresentationEvent == nil else { throw TestFailure("Matching consume ID must clear event") }

            // Item 6: Custom snippets preserve variable template & autoExecute semantics.
            let paramSnippet = TerminalSnippet(title: "Logs", commandTemplate: "journalctl -u {{svc:nginx}}", autoExecute: true)
            let directAuto = TerminalSnippet(title: "Disk", commandTemplate: "df -h", autoExecute: true)
            let directDraft = TerminalSnippet(title: "Draft", commandTemplate: "rm -rf ", autoExecute: false)
            driver.syncCustomSnippets([paramSnippet, directAuto, directDraft])
            driver.selectCustomSnippet(paramSnippet)
            guard driver.pendingPresentationEvent?.kind == .openSnippets(parameterSnippet: paramSnippet) else {
                throw TestFailure("Parameterized snippet must emit .openSnippets(parameterSnippet:) to 06C-C")
            }
            driver.selectCustomSnippet(directAuto)
            driver.selectCustomSnippet(directDraft)
            guard driver.sentInputs == [.text("df -h\r"), .text("rm -rf ")] else {
                throw TestFailure("Snippet autoExecute semantics must distinguish \\r vs draft text")
            }

            // Item 7: Scrollback lock calls Core scroll API via lockScrollback / toggleScrollbackLock.
            guard driver.canLockScrollback, !driver.state.scroll.isUserScrolling else {
                throw TestFailure("Normal screen with history should allow locking scrollback")
            }
            driver.toggleScrollbackLock()
            guard driver.state.scroll.isUserScrolling, driver.scrollLockCalls == 1 else {
                throw TestFailure("toggleScrollbackLock from bottom must lock scrollback via Core scroll")
            }
            driver.toggleScrollbackLock()
            guard !driver.state.scroll.isUserScrolling, driver.scrollToBottomCalls == 1 else {
                throw TestFailure("toggleScrollbackLock while locked must scrollToBottom")
            }

            // Item 8: Unopened managed active session with checkpoint -> delete history only, keep process running.
            let activeCheckpointID = UUID()
            let unopenedManagedWithCheckpoint = MobileTerminalActiveEntry(
                id: "peer-mac|pty-live-cp", openSessionID: nil, checkpointSessionID: activeCheckpointID,
                hostNodeID: "peer-mac", ptySessionID: "pty-live-cp", title: "build",
                terminalTitle: nil, subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "peer-mac"),
                routeSource: .session(nil), controlRole: nil, canWrite: false, isShareGuest: false,
                shareExpiresAt: nil, isPeerOffline: false, startedAt: Date(), activity: .runningCommand
            )
            let historyEntry = MobileTerminalHistoryEntry(
                id: UUID(), hostNodeID: "self-ios", ptySessionID: nil, title: "direct-ssh",
                subtitle: "deploy@192.0.2.10:22", savedAt: Date(), hosting: .inProcess,
                isHostExitConfirmed: false, canReconnectAsNew: true
            )
            let recovery = FakeMobileTerminalRecoveryController(
                snapshot: MobileTerminalRecoverySnapshot(
                    activeEntries: [unopenedManagedWithCheckpoint], historyEntries: [historyEntry],
                    isLoadingRemoteSessions: false, offlinePeerNodeIDs: [], lastErrorMessage: nil
                ),
                openSessionIDs: [driver.id]
            )
            guard unopenedManagedWithCheckpoint.hasLocalCheckpoint else {
                throw TestFailure("Unopened active entry with checkpointSessionID must report hasLocalCheckpoint")
            }
            let histOnlyResult = await recovery.forgetHistoryOnlyForUnopenedActiveEntry(unopenedManagedWithCheckpoint)
            guard histOnlyResult == .forgotten,
                  recovery.forgottenActiveHistoryIDs == [activeCheckpointID],
                  recovery.terminatedRemotePTYIDs.isEmpty,
                  recovery.recoverySnapshot.activeEntries.count == 1,
                  recovery.recoverySnapshot.activeEntries[0].checkpointSessionID == nil else {
                throw TestFailure("History-only forget on unopened managed active entry must clear checkpoint while preserving running process")
            }

            guard driver.currentAttachmentIdentity == nil else {
                throw TestFailure("Fake driver without attached identity should report nil currentAttachmentIdentity")
            }
            driver.nextForgetOutcome = .removalFailed(hostExitConfirmed: true)
            guard await driver.forget(.historyOnly) == .removalFailed(hostExitConfirmed: true),
                  driver.pendingRemovalRetry == MobileTerminalRemovalRetryState(hostExitConfirmed: true) else {
                throw TestFailure("removalFailed must record pendingRemovalRetry")
            }
            driver.nextForgetOutcome = .targetChanged
            guard await driver.forget(.historyOnly) == .targetChanged,
                  driver.pendingRemovalRetry == MobileTerminalRemovalRetryState(hostExitConfirmed: true) else {
                throw TestFailure("targetChanged must preserve existing pendingRemovalRetry")
            }
            driver.nextForgetOutcome = .forgotten
            guard await driver.forget(.historyOnly) == .forgotten,
                  driver.pendingRemovalRetry == nil,
                  driver.recordedForgetModes == [.historyOnly, .historyOnly, .historyOnly] else {
                throw TestFailure("Retry forget(.historyOnly) succeeding must clear pendingRemovalRetry")
            }

            let windowProvider = FakeMobileWindowRenderThreadProvider()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            _ = windowProvider.renderThread(for: window)
        }
    }
}
#endif
